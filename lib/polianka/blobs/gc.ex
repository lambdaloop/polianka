defmodule Polianka.Blobs.Gc do
  @moduledoc """
  Blob storage review and garbage collection, after the Python hub's storage.py (keep/delete/restore,
  the 14-day trash) but as a job that is **dry-run unless `apply: true`**.

  A blob file is a GC candidate only when all hold:
    * no row of any core.db table (events, entities, ...; the `blobs` index itself excluded) mentions its sha,
    * it is not pinned (`pin/2`; pins live in `<data>/storage/pins.json`, outside core.db),
    * its index row is not `origin = "derived"` (derived blobs belong to their parent, as in storage.py),
    * its file is older than `min_age_days` (default 30) — fresh uploads are not referenced yet.

  Applying moves candidates to `<data>/trash/blobs/<sha>` with a `<sha>.json` note (when, bytes) and drops
  their plain/derived caches; the index row stays, so a re-upload simply rewrites the file and
  `restore/2` moves it back. `purge/1` deletes trash older than 14 days (`trash_days`), also dry-run first.
  `prune_caches/1` drops plain/derivative cache files not touched for `cache_days` (default 14).

      Polianka.Blobs.Gc.run()                 # report only
      Polianka.Blobs.Gc.run(apply: true)      # move candidates to the trash
  """
  alias Polianka.{Blobs, EventStore}
  alias Polianka.EventStore.Reader
  alias Polianka.Persist.Raw

  @hex ~r/[0-9a-f]{64}/

  @doc """
  Deleting or trashing needs both `apply: true` and `config :polianka, blob_gc_apply: true`, which is off
  by default: on the live store GC only reports what it would do until Lili approves after a dry-run report.
  """
  def apply?(opts), do: opts[:apply] == true and Polianka.Config.get(:blob_gc_apply) == true
  @page 2_000

  # ------------------------------------------------------------------ plan / run
  @doc "The GC report; with `apply: true` the candidates are moved to the trash."
  def run(opts \\ []) do
    {:ok, dir} = Blobs.blobs_dir(opts)
    store = opts[:store] || EventStore
    min_age = Keyword.get(opts, :min_age_days, 30) * 86_400
    now = System.os_time(:second)
    refs = referenced(store)
    pins = pins(opts)
    derived = derived(store)

    files = list(dir)

    {cands, kept} =
      Enum.split_with(files, fn %{sha: s, mtime: t} ->
        not MapSet.member?(refs, s) and not MapSet.member?(pins, s) and not MapSet.member?(derived, s) and
          now - t >= min_age
      end)

    why = fn f -> Map.put(f, :kept, kept_reason(f, refs, pins, derived)) end

    moved = if apply?(opts), do: Enum.flat_map(cands, &trash(dir, &1, now, opts)), else: []

    %{
      dry_run: !apply?(opts),
      files: length(files),
      bytes: Enum.sum(Enum.map(files, & &1.bytes)),
      candidates: cands,
      candidate_bytes: Enum.sum(Enum.map(cands, & &1.bytes)),
      kept: kept |> Enum.map(why) |> Enum.frequencies_by(& &1.kept),
      trashed: moved
    }
  end

  defp kept_reason(%{sha: s}, refs, pins, derived) do
    cond do
      MapSet.member?(refs, s) -> :referenced
      MapSet.member?(pins, s) -> :pinned
      MapSet.member?(derived, s) -> :derived
      true -> :young
    end
  end

  defp list(dir) do
    for a <- ls(dir),
        String.match?(a, ~r/\A[0-9a-f]{2}\z/),
        r <- ls(Path.join(dir, a)),
        sha = a <> r,
        String.match?(sha, ~r/\A[0-9a-f]{64}\z/),
        {:ok, %{type: :regular, size: n, mtime: t}} <- [File.stat(Path.join([dir, a, r]), time: :posix)],
        do: %{sha: sha, bytes: n, mtime: t}
  end

  defp ls(d),
    do:
      (case File.ls(d) do
         {:ok, l} -> l
         _ -> []
       end)

  # every 64-hex string in every non-`blobs` table, read in rowid pages
  @doc false
  def referenced(store) do
    {:ok, tabs} =
      Reader.q(
        store,
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT IN ('blobs') AND name NOT LIKE 'sqlite_%'",
        [],
        30_000
      )

    Enum.reduce(tabs, MapSet.new(), fn [t], acc -> scan(store, t, 0, acc) end)
  end

  defp scan(store, t, after_id, acc) do
    q = ~s(SELECT rowid, * FROM "#{String.replace(t, "\"", "")}" WHERE rowid > ?1 ORDER BY rowid LIMIT #{@page})

    case Reader.q(store, q, [after_id], 60_000) do
      {:ok, []} ->
        acc

      {:ok, rows} ->
        acc = Enum.reduce(rows, acc, fn [_ | cols], a -> Enum.reduce(cols, a, &shas/2) end)
        scan(store, t, rows |> List.last() |> hd(), acc)

      _ ->
        # WITHOUT ROWID table: one full read
        case Reader.q(store, ~s(SELECT * FROM "#{String.replace(t, "\"", "")}"), [], 60_000) do
          {:ok, rows} -> Enum.reduce(rows, acc, fn cols, a -> Enum.reduce(cols, a, &shas/2) end)
          _ -> raise "cannot scan table #{t}: refusing to GC without a complete reference set"
        end
    end
  end

  # A zstd payload column (enc `z`, any payload over 256 B) holds its sha only inside the compressed
  # frame, so it is decoded first; one that does not decode would hide references, so GC refuses.
  @doc false
  def shas(<<0x28, 0xB5, 0x2F, 0xFD, _::binary>> = z, acc) do
    case decode_zstd(z) do
      {:ok, text} ->
        shas_in(text, acc)

      {:error, detail} ->
        raise "cannot decode a zstd value (#{detail}): refusing to GC without a complete reference set"
    end
  end

  def shas(v, acc) when is_binary(v), do: shas_in(v, acc)
  def shas(_, acc), do: acc

  defp decode_zstd(z) do
    {:ok, Reader.payload(z)}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    _, e -> {:error, inspect(e)}
  end

  defp shas_in(v, acc),
    do: @hex |> Regex.scan(String.downcase(v)) |> Enum.reduce(acc, fn [s], a -> MapSet.put(a, s) end)

  defp derived(store) do
    case Reader.q(store, "SELECT sha256 FROM blobs WHERE origin = 'derived'", [], 30_000) do
      {:ok, rows} -> MapSet.new(rows, &hd/1)
      _ -> raise "cannot read the blobs index"
    end
  end

  # ------------------------------------------------------------------ trash
  defp root(opts), do: opts |> Blobs.blobs_dir() |> elem(1) |> Path.dirname()
  defp trash_dir(opts), do: Path.join([root(opts), "trash", "blobs"])

  defp trash(dir, %{sha: s, bytes: n}, now, opts) do
    td = trash_dir(opts)
    File.mkdir_p!(td)
    Raw.write!(:blob, Path.join(td, s <> ".json"), JSON.encode!(%{trashed_at: now, bytes: n}))

    case Raw.rename(:blob, Blobs.path(dir, s), Path.join(td, s)) do
      :ok ->
        drop_caches(dir, s)
        [s]

      _ ->
        File.rm(Path.join(td, s <> ".json"))
        []
    end
  end

  defp drop_caches(dir, s) do
    File.rm(Blobs.path(Blobs.plain_dir(dir), s))
    d = Path.join(Blobs.Derive.derived_dir(dir), binary_part(s, 0, 2))
    for f <- ls(d), String.starts_with?(f, s), do: File.rm(Path.join(d, f))
  end

  @doc "Trash entries: `[%{sha, bytes, trashed_at}]`."
  def trash_list(opts \\ []) do
    td = trash_dir(opts)

    for f <- ls(td), String.ends_with?(f, ".json"), sha = Path.rootname(f), File.regular?(Path.join(td, sha)) do
      m = with {:ok, b} <- File.read(Path.join(td, f)), {:ok, m} <- JSON.decode(b), do: m, else: (_ -> %{})
      %{sha: sha, bytes: m["bytes"], trashed_at: m["trashed_at"] || 0}
    end
  end

  @doc "Move trashed blobs back; returns the restored shas."
  def restore(shas, opts \\ []) do
    {:ok, dir} = Blobs.blobs_dir(opts)
    td = trash_dir(opts)

    for s <- shas, File.regular?(Path.join(td, s)) do
      dst = Blobs.path(dir, s)
      File.mkdir_p!(Path.dirname(dst))

      if File.exists?(dst),
        do: File.rm!(Path.join(td, s)),
        else: Raw.rename!(:blob, Path.join(td, s), dst)

      File.rm(Path.join(td, s <> ".json"))
      s
    end
  end

  @doc "Trash entries older than `trash_days` (14); deleted only with `apply: true`."
  def purge(opts \\ []) do
    cutoff = System.os_time(:second) - Keyword.get(opts, :trash_days, 14) * 86_400
    td = trash_dir(opts)
    old = Enum.filter(trash_list(opts), &(&1.trashed_at <= cutoff))

    if apply?(opts),
      do:
        Enum.each(old, fn e ->
          File.rm(Path.join(td, e.sha))
          File.rm(Path.join(td, e.sha <> ".json"))
        end)

    %{dry_run: !apply?(opts), purged: Enum.map(old, & &1.sha), bytes: Enum.sum(Enum.map(old, &(&1.bytes || 0)))}
  end

  @doc "Plain/derivative cache files untouched for `cache_days` (14); deleted only with `apply: true`."
  def prune_caches(opts \\ []) do
    {:ok, dir} = Blobs.blobs_dir(opts)
    cutoff = System.os_time(:second) - Keyword.get(opts, :cache_days, 14) * 86_400

    old =
      for base <- [Blobs.plain_dir(dir), Blobs.Derive.derived_dir(dir)],
          a <- ls(base),
          f <- ls(Path.join(base, a)),
          p = Path.join([base, a, f]),
          {:ok, %{type: :regular, atime: at, mtime: mt, size: n}} <- [File.stat(p, time: :posix)],
          max(at, mt) <= cutoff,
          do: {p, n}

    if apply?(opts), do: Enum.each(old, fn {p, _} -> File.rm(p) end)
    %{dry_run: !apply?(opts), files: length(old), bytes: Enum.sum(Enum.map(old, &elem(&1, 1)))}
  end

  # ------------------------------------------------------------------ pins
  defp pins_file(opts), do: Path.join([root(opts), "storage", "pins.json"])

  @doc "Pinned shas (kept by GC)."
  def pins(opts \\ []) do
    with {:ok, b} <- File.read(pins_file(opts)),
         {:ok, l} when is_list(l) <- JSON.decode(b),
         do: MapSet.new(l),
         else: (_ -> MapSet.new())
  end

  def pin(shas, opts \\ []), do: write_pins(MapSet.union(pins(opts), MapSet.new(valid(shas))), opts)
  def unpin(shas, opts \\ []), do: write_pins(MapSet.difference(pins(opts), MapSet.new(shas)), opts)

  defp valid(shas), do: Enum.filter(shas, &String.match?(&1, ~r/\A[0-9a-f]{64}\z/))

  defp write_pins(set, opts) do
    f = pins_file(opts)
    File.mkdir_p!(Path.dirname(f))
    Polianka.Persist.put_bytes!(:blob_pins, f, JSON.encode!(Enum.sort(set)))
    set
  end
end
