defmodule Polianka.Topic.Export.Verify do
  @moduledoc """
  Checks an export directory (`mix topic.export`) against the numbers recorded in its `export.json`
  (plan B2): the event digest (a hash of the stored columns, so a copy that is not verbatim shows),
  the boundary parser over every event, a replay through `Polianka.Projection` whose portable hash and
  plain dump hash must equal the ones taken from the source, and the entity, blob and command counts.

  `summary/2` is the shared measure: the exporter takes it from the source copy, the verifier takes it again
  from the new `topic.db`, so equal summaries mean the move lost nothing.
  """
  alias Exqlite.Sqlite3
  alias Polianka.Blobs
  alias Polianka.Boundary
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Projection
  alias Polianka.Projection.Portable
  alias Polianka.Topic.{Store, TablesParity}

  @page 2_000
  @event_sql "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE topic = ?1 AND seq > ?2 ORDER BY seq LIMIT #{@page}"

  @doc """
  Measure `topic` in an open db: `events`, `head_seq`, `max_rowid`, `digest`, `portable_hash`, `plain_hash`,
  `parse_failures`, `projection_errors`, `entities` (count by kind).
  """
  def summary(db, topic) do
    acc = %{n: 0, head: 0, max_rowid: 0, ctx: :crypto.hash_init(:sha256), proj: Projection.new(), bad: 0}
    acc = pages(db, topic, 0, acc)
    dump = Projection.dump(acc.proj)

    %{
      "events" => acc.n,
      "head_seq" => acc.head,
      "max_rowid" => acc.max_rowid,
      "digest" => acc.ctx |> :crypto.hash_final() |> Base.encode16(case: :lower),
      "portable_hash" => Portable.hash(dump),
      "plain_hash" =>
        dump |> TablesParity.canonical_json() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower),
      "parse_failures" => acc.bad,
      "projection_errors" => length(acc.proj.errors),
      "entities" => entity_counts(db, topic)
    }
  end

  defp pages(db, topic, after_seq, acc) do
    case rows(db, @event_sql, [topic, after_seq]) do
      [] -> acc
      rows -> pages(db, topic, List.last(rows) |> Enum.at(3), Enum.reduce(rows, acc, &step/2))
    end
  end

  defp step([rowid, id, _topic, seq, _node, _gen, ts, _rat, type, _class, _take, _origin, _v, payload | _] = row, acc) do
    ev = Reader.decode(row)
    bad = if match?({:ok, _}, Boundary.Event.parse_event(%{"type" => type, "payload" => ev["payload"]})), do: 0, else: 1

    ctx =
      :crypto.hash_update(acc.ctx, [id, "|", Integer.to_string(seq), "|", type, "|", ts, "|", to_string(payload), "\n"])

    %{
      acc
      | n: acc.n + 1,
        head: seq,
        max_rowid: max(acc.max_rowid, rowid),
        ctx: ctx,
        bad: acc.bad + bad,
        proj: Projection.apply(acc.proj, ev)
    }
  end

  defp entity_counts(db, topic) do
    for [k, n] <- rows(db, "SELECT kind, count(*) FROM entities WHERE topic = ?1 GROUP BY kind", [topic]),
        into: %{},
        do: {k, n}
  end

  @doc false
  def rows(db, sql, params) do
    case Sql.all(db, sql, params) do
      {:ok, r} -> r
      {:error, e} -> throw({:sql, sql, e})
    end
  end

  @doc """
  Verify the export under `dir`. Options: `topic` (one id), `blobs` (`:exists` default or `:hash`).
  `%{ok?: boolean, topics: [%{topic, ok?, failures}], failures: [string]}`.
  """
  def run(dir, opts \\ []) do
    case read_manifest(dir) do
      {:ok, man} ->
        entries = Enum.filter(man["topics"], &(is_nil(opts[:topic]) or &1["topic"] == opts[:topic]))
        missing = if opts[:topic] && entries == [], do: ["topic #{opts[:topic]} is not in export.json"], else: []
        topics = Enum.map(entries, &verify_topic(dir, &1, opts))
        failures = missing ++ Enum.flat_map(topics, fn t -> Enum.map(t.failures, &"#{t.topic}: #{&1}") end)
        %{ok?: failures == [], topics: topics, failures: failures}

      {:error, reason} ->
        %{ok?: false, topics: [], failures: ["export.json: #{inspect(reason)}"]}
    end
  end

  defp read_manifest(dir) do
    with {:ok, bin} <- File.read(Path.join(dir, "export.json")), do: JSON.decode(bin)
  end

  defp verify_topic(dir, %{"topic" => topic} = want, opts) do
    path = Store.topic_db_path(dir, topic)

    failures =
      if File.regular?(path) do
        check(dir, path, want, opts)
      else
        ["missing #{path}"]
      end

    %{topic: topic, ok?: failures == [], failures: failures}
  end

  defp check(dir, path, %{"topic" => topic} = want, opts) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      got = summary(db, topic)
      summary_diff(got, want) ++ meta_diff(db, want) ++ blob_diff(dir, db, topic, opts) ++ command_diff(dir, db, want)
    catch
      kind, e -> ["verify crashed: #{inspect({kind, e})}"]
    after
      Sqlite3.close(db)
    end
  end

  @compared ~w(events head_seq max_rowid digest portable_hash plain_hash entities)
  defp summary_diff(got, want) do
    diffs =
      for k <- @compared, got[k] != want[k], do: "#{k}: export.json #{inspect(want[k])}, topic.db #{inspect(got[k])}"

    bad = if got["parse_failures"] == 0, do: [], else: ["#{got["parse_failures"]} event(s) the boundary parser rejects"]
    diffs ++ bad
  end

  defp meta_diff(db, want) do
    expect = [
      {"schema_version", Integer.to_string(Store.schema_version())},
      {"head_seq", Integer.to_string(want["head_seq"])}
    ]

    for {k, v} <- expect,
        got = rows(db, "SELECT v FROM meta WHERE k = ?1", [k]),
        got != [[v]],
        do: "meta #{k} is #{inspect(got)}, expected #{v}"
  end

  defp blob_diff(dir, db, topic, opts) do
    for [sha, bytes] <- rows(db, "SELECT sha256, bytes FROM blobs ORDER BY sha256", []),
        reason = blob_problem(Path.join([dir, "topics", topic, "blobs"]), sha, bytes, opts[:blobs]),
        do: "blob #{sha}: #{reason}"
  end

  defp blob_problem(bdir, sha, bytes, mode) do
    path = Blobs.path(bdir, sha)

    cond do
      not File.regular?(path) -> "file missing"
      mode == :hash -> hash_problem(path, sha, bytes)
      true -> nil
    end
  end

  defp hash_problem(path, sha, bytes) do
    plain = path |> File.read!() |> EventStore.unzstd()

    cond do
      byte_size(plain) != bytes -> "size #{byte_size(plain)} != #{bytes}"
      :crypto.hash(:sha256, plain) |> Base.encode16(case: :lower) != sha -> "sha256 mismatch"
      true -> nil
    end
  end

  defp command_diff(dir, db, %{"topic" => topic} = want) do
    [[applied]] = rows(db, "SELECT count(*) FROM command_history", [])
    pending = pending_count(dir, topic)
    want_c = want["commands"] || %{}

    for {name, got, exp} <- [{"applied", applied, want_c["applied"]}, {"pending", pending, want_c["pending"]}],
        got != exp,
        do: "commands #{name}: export.json #{inspect(exp)}, found #{got}"
  end

  defp pending_count(dir, topic) do
    path = Path.join([dir, "topics", topic, "pending_cmds.json"])

    with {:ok, bin} <- File.read(path), {:ok, l} when is_list(l) <- JSON.decode(bin) do
      length(l)
    else
      _ -> -1
    end
  end

  @doc "One line per topic then a verdict, for a terminal."
  def render(%{topics: topics, ok?: ok?, failures: failures}) do
    lines = for t <- topics, do: "#{if t.ok?, do: "ok  ", else: "FAIL"} #{t.topic}"
    Enum.join(lines ++ Enum.map(failures, &"  #{&1}") ++ ["verify: " <> if(ok?, do: "ok", else: "FAILED")], "\n")
  end
end
