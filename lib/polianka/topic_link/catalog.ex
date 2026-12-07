defmodule Polianka.TopicLink.Catalog do
  @moduledoc """
  Who owns a topic, one entity per topic: kind `topic_owner`, id = topic, all under the entity topic
  `hub:owners` (so a topic export, which copies a topic's own entities, never carries them).

  Data: `%{"owner" => "live" | "topic_node", "home", "window_epoch", "node_epoch", "head_seq", "moved_at"}`.
  No row means `owner = live`, so nothing changes until the migration writes rows.

  `decide/3` is the whole rule for what a topic node's `hello` means (S3), `reconcile/4` applies its verdict.

  Records (switch kind `topic_home`, per topic): in `"old"` mode (the default, and under rollback) only the entity
  rows exist. In `"shadow"` a write also writes the `topic_home` wanted record (data = the row, writer `hub`, owner
  `node:<topic>`), and a read returns the entity row while comparing it with the record (`Records.Shadow`). In
  `"new"` a write writes only the record and a read returns the record's row (the entity row when no record was
  written yet). `version/1` and `since/3` give the node a cursor over the records. The migration window stays an
  entity.

  Hand-back: a `topic_owner_handback` entity per topic (`%{"seq" => records seq}`) holds the seq of the record the
  entity row last matched. Back in old mode (a switch set to old, or the rollback flag), a read of a topic whose
  record is newer than that writes the record's row into the entity (and the marker) and returns it, so picks made
  in new mode are not lost. An old-mode write moves the marker to the record's seq, and a new-mode read of a
  record not newer than the marker whose entity row differs takes the entity row (old-mode picks win going back
  to new). Topics that never had a record read and write exactly as before.
  """
  require Logger

  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.Records.{Record, Shadow, Store, Switch}
  alias Polianka.TopicLink.Forward

  @kind "topic_owner"
  @bucket "hub:owners"
  @window_kind "migration_window"
  @states ~w(idle preflight frozen closing draining exporting flipped smoke done rolling_back rolled_back aborted)
  @live %{"owner" => "live", "window_epoch" => 0}
  @rec "topic_home"
  @handback "topic_owner_handback"

  @doc "The owner row of `topic` (the default live row when none was written)."
  @spec get(term, String.t()) :: map
  def get(store, topic) do
    row =
      case Reader.entity_get(store, @kind, topic) do
        %{} = row -> row
        _ -> nil
      end

    read(store, topic, row)
  end

  @doc "Like `get/2` but a store that fails raises: routing must never read a broken store as `live` (R6)."
  def get!(store, topic) do
    row =
      case Reader.entity_get(store, @kind, topic) do
        %{} = row -> row
        nil -> nil
        e -> raise "owner catalog unreadable: #{inspect(e, limit: 5)}"
      end

    read(store, topic, row, mode(store, topic))
  end

  @doc "Like `all/1` but a store that fails raises."
  def all!(store) do
    case Reader.entities(store, @kind, @bucket) do
      rows when is_list(rows) -> read_all(store, Map.new(rows), modes(store))
      e -> raise "owner catalog unreadable: #{inspect(e, limit: 5)}"
    end
  end

  @doc "The owner row of a topic that lives on a node: `slug` and `cwd` let the live node refuse an old pjcode."
  @spec moved_row(String.t(), non_neg_integer, String.t() | nil, String.t() | nil) :: map
  def moved_row(home, window_epoch, slug, cwd) do
    %{
      "owner" => "topic_node",
      "home" => home,
      "window_epoch" => window_epoch,
      "slug" => slug,
      "cwd" => cwd,
      "moved_at" => System.os_time(:millisecond)
    }
  end

  @doc "Write the owner row of `topic`."
  @spec put(term, String.t(), map) :: :ok | {:error, term}
  def put(store, topic, %{} = row), do: write_rows(store, %{topic => row}, nil, Polianka.Config.get(:store_call_ms))

  @doc "The migration window states."
  def window_states, do: @states

  @doc "The migration window row (state, phase, epoch, since_ms, per-topic steps), or nil when there never was a window."
  @spec window_get(term) :: map | nil
  def window_get(store) do
    case Reader.entity_get(store, @window_kind, "window") do
      %{} = row -> row
      _ -> nil
    end
  end

  @doc "Write the window row: `state` must be one of `window_states/0`."
  @spec window_put(term, map) :: :ok | {:error, term}
  def window_put(store, %{"state" => s} = row) when s in @states do
    case EventStore.entity_put(store, @window_kind, "window", @bucket, row) do
      {:ok, _} -> :ok
      :ok -> :ok
      e -> {:error, e}
    end
  end

  @doc "Write many owner rows (`%{topic => row}`) plus, optionally, the window row in ONE store transaction."
  @spec put_many(term, %{String.t() => map}, map | nil) :: :ok | {:error, term}
  def put_many(store, rows, window \\ nil), do: write_rows(store, rows, window, 120_000)

  defp write_rows(store, rows, window, timeout) do
    modes = safe_modes(store)

    recs = if modes == %{}, do: %{}, else: records(store)

    with :ok <- put_records(store, rows, modes, recs) do
      # new-mode topics live in their record only; the others (and topics whose record is a lane H home decision,
      # whose catalog stays an entity mirror) keep their entity row (and its hand-back marker)
      old = Map.reject(rows, fn {t, _} -> Map.get(modes, t) == "new" and not home_decision?(recs[t]) end)
      seqs = if old == %{}, do: %{}, else: record_seqs(store)
      ents = for {t, r} <- old, do: {@kind, t, @bucket, r}
      marks = for {t, _} <- old, s = seqs[t], do: {@handback, t, @bucket, %{"seq" => s}}
      ents = ents ++ marks ++ if(window, do: [{@window_kind, "window", @bucket, window}], else: [])

      res = if ents == [], do: :ok, else: EventStore.entity_put_many(store, ents, timeout)
      Forward.invalidate()

      case res do
        :ok -> :ok
        {:ok, _} -> :ok
        e -> {:error, e}
      end
    end
  end

  @doc "Every written owner row as `%{topic => row}`."
  @spec all(term) :: %{String.t() => map}
  def all(store) do
    case Reader.entities(store, @kind, @bucket) do
      rows when is_list(rows) -> read_all(store, Map.new(rows), safe_modes(store))
      _ -> %{}
    end
  end

  @doc """
  The catalog version a node pulls by: the highest records seq of a `topic_home` wanted record (0 when none).
  Records seqs are reassigned on every write, so a cursor at this value has seen every row change before it.
  """
  @spec version(term) :: non_neg_integer
  def version(store) do
    store
    |> Store.list(kinds: [@rec], half: "wanted")
    |> Enum.reduce(0, fn %Record{seq: s}, acc -> max(s, acc) end)
  end

  @doc "Owner rows changed after `cursor`, as `{%{topic => row}, next_cursor}` (at most `limit` rows)."
  @spec since(term, non_neg_integer, pos_integer) :: {%{String.t() => map}, non_neg_integer}
  def since(store, cursor, limit \\ 500) do
    {recs, next} = Store.since(store, cursor, [kinds: [@rec], half: "wanted"], limit)
    {for(r <- recs, not home_decision?(r), into: %{}, do: {r.id, record_row(r) || @live}), next}
  end

  @doc """
  Write the `topic_home` record of every entity row whose topic is in shadow or new mode and whose record is
  missing or differs (before a flip, for rows written while the topic was old). Returns the topics written.
  """
  @spec backfill(term) :: {:ok, [String.t()]} | {:error, term}
  def backfill(store) do
    rows =
      case Reader.entities(store, @kind, @bucket) do
        rows when is_list(rows) -> Map.new(rows)
        _ -> %{}
      end

    modes = modes(store)
    recs = records(store)

    todo =
      for {t, r} <- rows,
          Map.get(modes, t, "old") != "old",
          not home_decision?(recs[t]),
          record_row(recs[t]) != r,
          into: %{},
          do: {t, r}

    case put_records(store, todo, modes, recs) do
      :ok -> {:ok, todo |> Map.keys() |> Enum.sort()}
      e -> e
    end
  end

  @doc "The `topic_home` mode of `topic` (`\"old\"` under rollback or with no switch record)."
  @spec mode(term, String.t()) :: String.t()
  def mode(store, topic), do: Switch.mode(store, @rec, topic)

  # `get/2` never raises: a records side it cannot read is the old path
  defp read(store, topic, row) do
    mode =
      try do
        mode(store, topic)
      rescue
        e ->
          Logger.warning("owner catalog: switch unreadable, reading entities: #{Exception.message(e)}")
          "old"
      end

    read(store, topic, row, mode)
  end

  defp read(store, topic, row, "old"), do: hand_back(store, topic, row) || @live

  defp read(store, topic, row, "shadow"),
    do: Shadow.run(@rec, topic, row || @live, fn -> record_row(store, topic) || row || @live end)

  defp read(store, topic, row, "new") do
    case Store.get(store, @rec, topic, "wanted") do
      %Record{} = r -> if(home_decision?(r), do: row || @live, else: read_record(store, topic, r, row))
      nil -> row || @live
    end
  end

  defp read_all(store, rows, modes) do
    recs = records(store)
    marks = if recs == %{}, do: %{}, else: markers(store)

    # record-only topics: written in new mode (read there, or handed back in old)
    topics = Enum.uniq(Map.keys(rows) ++ for({t, r} <- recs, Map.get(modes, t) != "shadow", record_row(r), do: t))

    Map.new(topics, fn t ->
      old = rows[t]
      rec = recs[t]
      mark = Map.get(marks, t, 0)

      case Map.get(modes, t, "old") do
        "old" -> {t, if(rec, do: give_back(store, rec, old, mark), else: old)}
        "shadow" -> {t, Shadow.run(@rec, t, old || @live, fn -> record_row(rec) || old || @live end)}
        "new" -> {t, take_back_row(store, rec, old, mark)}
      end
    end)
    |> Map.reject(fn {_, r} -> r == nil end)
  end

  defp take_back_row(store, %Record{} = rec, old, mark) do
    if home_decision?(rec), do: old, else: take_back(store, rec, old, mark) || old
  end

  defp take_back_row(_store, nil, old, _mark), do: old

  defp record_row(%Record{state: "active", data: %{"owner" => _} = d}), do: d
  defp record_row(_), do: nil

  # A `topic_home` wanted whose data is not an owner row (no `"owner"`: lane H's `%{"home", "slug", "cwd", "from"}`,
  # written by the backfill, a move or Lili) is a home decision, not a catalog row: this adapter neither reads it as
  # the row, hands it back, takes it back nor overwrites it, and the topic's catalog stays its entity row, which
  # `Polianka.TopicLink.HomeBackfill` keeps current (mirror on a finished move, rebuild under rollback).
  defp home_decision?(%Record{data: %{} = d}), do: not Map.has_key?(d, "owner")
  defp home_decision?(_), do: false

  defp read_record(store, topic, r, row), do: take_back(store, r, row, marker(store, topic)) || row || @live

  defp record_row(store, topic) do
    record_row(Store.get(store, @rec, topic, "wanted"))
  rescue
    _ -> nil
  end

  # every topic_home wanted record, `%{topic => record}` (none when the records side cannot be read)
  defp records(store) do
    Map.new(Store.list(store, kinds: [@rec], half: "wanted"), &{&1.id, &1})
  rescue
    e ->
      Logger.warning("owner catalog: records unreadable, entity rows only: #{Exception.message(e)}")
      %{}
  end

  defp record_seqs(store), do: Map.new(records(store), fn {t, r} -> {t, r.seq} end)

  defp marker(store, topic) do
    case Reader.entity_get(store, @handback, topic) do
      %{"seq" => s} when is_integer(s) -> s
      _ -> 0
    end
  end

  defp markers(store) do
    case Reader.entities(store, @handback, @bucket) do
      rows when is_list(rows) -> for {t, %{"seq" => s}} <- rows, is_integer(s), into: %{}, do: {t, s}
      _ -> %{}
    end
  end

  # old mode: the record (written in new mode) is newer than the entity row, which takes it
  defp hand_back(store, topic, row) do
    case Store.get(store, @rec, topic, "wanted") do
      %Record{} = r -> give_back(store, r, row, marker(store, topic))
      nil -> row
    end
  rescue
    e ->
      Logger.warning("owner catalog: records unreadable, entity row as is: #{Exception.message(e)}")
      row
  end

  defp give_back(store, %Record{seq: s} = r, row, mark) do
    case record_row(r) do
      %{} = rrow when s > mark ->
        ents = [{@kind, r.id, @bucket, rrow}, {@handback, r.id, @bucket, %{"seq" => s}}]

        case EventStore.entity_put_many(store, ents, 120_000) do
          :ok ->
            Forward.invalidate()

          {:ok, _} ->
            Forward.invalidate()

          e ->
            Logger.warning("owner catalog: hand-back of #{r.id} not written: #{inspect(e, limit: 5)}")
        end

        rrow

      _ ->
        row
    end
  end

  # new mode: an entity row written in old mode after the record was handed back is newer, the record takes it
  defp take_back(store, %Record{seq: s} = r, row, mark) do
    rrow = record_row(r)

    if is_map(row) and s <= mark and row != rrow do
      case Store.want(store, "hub", @rec, r.id, owner: Switch.owner(r.id), topic: r.id, data: row) do
        {:ok, _} -> :ok
        e -> Logger.warning("owner catalog: take-back of #{r.id} not written: #{inspect(e, limit: 5)}")
      end

      row
    else
      rrow
    end
  end

  # `%{topic => mode}` for every topic with a topic_home switch record (none under rollback)
  defp modes(store) do
    if Switch.rollback?() do
      %{}
    else
      for %Record{id: @rec <> ":" <> t} <- Store.list(store, kind: "switch", half: "wanted"),
          into: %{},
          do: {t, Switch.mode(store, @rec, t)}
    end
  end

  defp safe_modes(store) do
    modes(store)
  rescue
    e ->
      Logger.warning("owner catalog: switch unreadable, entity rows only: #{Exception.message(e)}")
      %{}
  end

  # records first, then the entity: a failed record write in new mode fails the put, in shadow it is logged
  defp put_records(store, rows, modes, recs) do
    ops =
      for {t, r} <- rows,
          Map.get(modes, t, "old") != "old",
          not home_decision?(recs[t]),
          record_row(recs[t]) != r do
        {:want, @rec, t, %{owner: Switch.owner(t), topic: t, data: r}}
      end

    new? = Enum.any?(rows, fn {t, _} -> Map.get(modes, t) == "new" end)

    case ops == [] or Store.write(store, "hub", ops) do
      true -> :ok
      {:ok, _} -> :ok
      e when new? -> {:error, {:records, e}}
      e -> shadow_failed(e)
    end
  end

  defp shadow_failed(e) do
    Logger.warning("owner catalog: shadow record write failed: #{inspect(e, limit: 5)}")
    :ok
  end

  @doc """
  The verdict on a `hello` (a map with string keys) for a topic whose hub-side last seq is `last_seq`:
  `:accept`, `{:take, row}` (the topic side is the truth, write `row`) or `{:nack, reason, text}`.

  - owner `topic_node`: the same home is accepted (an older window epoch than the row's is `stale_owner`), any other
    home is `not_home`;
  - owner `live`: a smoke hello or a hello whose window epoch is not above the row's is `not_home`; a higher window
    epoch with a head seq at or above the hub's is a hub restored from before the window, the topic side wins; a
    lower head seq is the stale side, `stale_owner`.
  """
  @spec decide(map, map, non_neg_integer) :: :accept | {:take, map} | {:nack, String.t(), String.t()}
  def decide(%{"owner" => "topic_node"} = row, h, _last) do
    cond do
      row["home"] != h["home"] ->
        {:nack, "not_home", "this topic lives on #{row["home"]}"}

      (h["window_epoch"] || 0) < (row["window_epoch"] || 0) ->
        {:nack, "stale_owner", "this node is behind the migration window"}

      true ->
        :accept
    end
  end

  def decide(row, h, last) do
    cond do
      h["mode"] == "smoke" ->
        {:nack, "not_home", "this topic is served by the live node"}

      (h["window_epoch"] || 0) <= (row["window_epoch"] || 0) ->
        {:nack, "not_home", "this topic is served by the live node"}

      (h["head_seq"] || 0) >= last ->
        {:take, taken(h)}

      true ->
        {:nack, "stale_owner", "the hub has events this node does not"}
    end
  end

  defp taken(h) do
    %{
      "owner" => "topic_node",
      "home" => h["home"],
      "window_epoch" => h["window_epoch"],
      "node_epoch" => h["node_epoch"],
      "head_seq" => h["head_seq"],
      "moved_at" => System.os_time(:millisecond)
    }
  end

  # a topic created on a node: no owner row, nothing of it on the hub, a normal hello: the node side is the truth
  defp verdict(store, topic, hello, last_seq) do
    unseen? =
      last_seq == 0 and hello["mode"] != "smoke" and Reader.entity_get(store, @kind, topic) == nil and
        record_row(store, topic) == nil

    if unseen?,
      do: {:take, moved_row(hello["home"], hello["window_epoch"] || 0, nil, nil)},
      else: decide(get(store, topic), hello, last_seq)
  end

  @doc "`decide/3` for the stored row, writing the row when the topic side wins. `:accept` or `{:nack, reason, text}`."
  @spec reconcile(term, String.t(), map, non_neg_integer) :: :accept | {:nack, String.t(), String.t()}
  def reconcile(store, topic, hello, last_seq) do
    case verdict(store, topic, hello, last_seq) do
      {:take, row} ->
        case put(store, topic, row) do
          :ok -> :accept
          {:error, _} -> {:nack, "unsupported", "the hub could not record the owner"}
        end

      verdict ->
        verdict
    end
  end
end
