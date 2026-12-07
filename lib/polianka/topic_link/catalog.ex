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

  ## The `topic_home` wanted data (one shape for lane G, this adapter, and lane H)

  Every writer (this adapter, `Polianka.TopicLink.HomeBackfill`, `Polianka.TopicLink.MoveRec`, Lili) writes, and
  every reader reads, one map (`home_data/2` builds it from a row, `home_row/2` reads the row back):

    * `"home"`: the host the topic lives on, always set. A live row's home is the core host (`core_host/0`), so a
      record of a live topic never reads as an empty home on the lane H side.
    * `"slug"`, `"cwd"`: the topic's folder (nil when unknown).
    * `"from"`, `"open"`: lane H's move/close state (`Polianka.TopicLink.HomeRec`), never touched by catalog
      writes: `"from"` stays through a catalog write during a move, even one naming another home (a hello/take
      verdict), and only lane H drops it once the home passed its handoff.
    * `"row"`: the owner catalog row this record was last written from, with `"home"` set (for a live row: the core
      host). It is the catalog row only while its `"home"` still equals the record's `"home"`: a lane H write that
      moves the home (a move, Lili) leaves it stale, and the row is then derived from `"home"`: the core host is
      `live`, any other host a `topic_node` row (window epoch kept from the stale row). So a move to the core host
      reads back as a live row, and a move back to the stamped home reads that home's last catalog row.

  Older records are read too: data with an `"owner"` and no `"row"` (this adapter's first shape) is the row itself;
  data with neither (lane H's first shape) is derived from `"home"`. `backfill/1` rewrites both into this shape
  (in shadow mode only topics with an entity row: an older record without one is left as is and reads through
  `home_row/2`).
  Every record write here is a compare-and-set on the version it was computed from (`expect:`), retried on a
  conflict.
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
  # the row keys of this adapter's first record shape (data = the row)
  @row_keys ~w(owner home window_epoch node_epoch head_seq moved_at slug cwd)
  @cas_tries 3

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

  @doc """
  Like `get!/2` but writes nothing: the row a read would hand back (old mode) or take back (new mode) is returned
  without writing it, and shadow mode reads the entity row without a shadow compare. A records side that fails
  raises too.
  """
  def peek!(store, topic) do
    row =
      case Reader.entity_get(store, @kind, topic) do
        %{} = row -> row
        nil -> nil
        e -> raise "owner catalog unreadable: #{inspect(e, limit: 5)}"
      end

    peek(store, topic, row, mode(store, topic)) || @live
  end

  defp peek(store, topic, row, "old") do
    with %Record{seq: s} = r <- Store.get(store, @rec, topic, "wanted"),
         %{} = rrow <- catalog_record_row(r),
         true <- s > marker(store, topic) do
      rrow
    else
      _ -> row
    end
  end

  defp peek(_store, _topic, row, "shadow"), do: row

  defp peek(store, topic, row, "new") do
    case Store.get(store, @rec, topic, "wanted") do
      %Record{seq: s} = r ->
        if is_map(row) and s <= marker(store, topic), do: row, else: record_row(r) || row

      nil ->
        row
    end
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

  @doc false
  # `put/3` computed from the records snapshot `recs` (`%{topic => record}`, possibly stale): the seam the
  # compare-and-set retry is tested through
  def put_from(store, topic, %{} = row, recs),
    do: write_rows(store, %{topic => row}, nil, Polianka.Config.get(:store_call_ms), recs)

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

  defp write_rows(store, rows, window, timeout, recs \\ nil) do
    modes = safe_modes(store)

    recs = if modes == %{}, do: %{}, else: recs || records(store)

    with :ok <- put_records(store, rows, modes, recs) do
      # new-mode topics live in their record only; the others keep their entity row (and its hand-back marker)
      old = Map.reject(rows, fn {t, _} -> Map.get(modes, t) == "new" end)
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
    {for(r <- recs, into: %{}, do: {r.id, record_row(r) || @live}), next}
  end

  @doc """
  The core host: where a live topic lives (`Polianka.Migrate.Flip.host/0`, the live node's machine). The `"home"` of
  a live row's record.
  """
  @spec core_host() :: String.t()
  def core_host, do: Polianka.Migrate.Flip.host()

  @doc """
  The `topic_home` wanted data for owner row `row` (see the moduledoc), keeping what `prev` (the record's current
  data, or nil) holds besides the row: lane H's `"open"` and `"from"`, `"slug"`/`"cwd"` the
  row does not name, and any other key.
  """
  @spec home_data(map, map | nil, String.t()) :: map
  def home_data(row, prev, core \\ core_host()) do
    home = row_home(row, core)
    prev = keep(prev)

    Map.merge(prev, %{
      "home" => home,
      "slug" => row["slug"] || prev["slug"],
      "cwd" => row["cwd"] || prev["cwd"],
      "row" => Map.put(row, "home", home)
    })
  end

  # what a catalog write keeps of the current data: all but the first shape's row keys (that data was the row)
  defp keep(%{"owner" => _} = d) when not is_map_key(d, "row"), do: Map.drop(d, @row_keys)
  defp keep(%{} = d), do: d
  defp keep(_), do: %{}

  @doc "The owner row a `topic_home` wanted data reads as (see the moduledoc): any shape, written by any lane."
  @spec home_row(map, String.t()) :: map
  def home_row(data, core \\ core_host())

  def home_row(%{"row" => %{"home" => h} = row, "home" => h}, _core), do: from_stamp(row)
  # the first shape: the data is the row (a live row names no home; one lane H gave a home reads as that home)
  def home_row(%{"owner" => "topic_node"} = d, _core) when not is_map_key(d, "row"), do: Map.drop(d, ["from", "open"])

  def home_row(%{"owner" => _} = d, _core) when not is_map_key(d, "row") and not is_map_key(d, "home"),
    do: Map.drop(d, ["from", "open"])

  def home_row(%{} = d, core) do
    we = (is_map(d["row"]) && d["row"]["window_epoch"]) || d["window_epoch"] || 0

    case d["home"] do
      h when h in [nil, core] -> %{"owner" => "live", "window_epoch" => we}
      h -> %{"owner" => "topic_node", "home" => h, "window_epoch" => we, "slug" => d["slug"], "cwd" => d["cwd"]}
    end
  end

  defp from_stamp(%{"owner" => "topic_node"} = row), do: row
  defp from_stamp(row), do: Map.delete(row, "home")

  defp row_home(%{"owner" => "topic_node"} = row, _core), do: row["home"]
  defp row_home(_row, core), do: core

  @doc "Every stored owner entity row as `%{topic => row}` (the old path's rows, whatever the mode)."
  @spec entities(term) :: %{String.t() => map}
  def entities(store) do
    case Reader.entities(store, @kind, @bucket) do
      rows when is_list(rows) -> Map.new(rows)
      _ -> %{}
    end
  end

  @doc """
  Write owner entity rows (`%{topic => row}`) whatever the topics' mode: the old path's rows only, no record and no
  hand-back marker (the records stay the newer pick). For a rebuild of the old path from the records.
  """
  @spec put_entities(term, %{String.t() => map}) :: :ok | {:error, term}
  def put_entities(store, rows) do
    res = EventStore.entity_put_many(store, for({t, r} <- rows, do: {@kind, t, @bucket, r}), 120_000)
    Forward.invalidate()

    case res do
      :ok -> :ok
      {:ok, _} -> :ok
      e -> {:error, e}
    end
  end

  @doc """
  Bring the `topic_home` record of every topic in shadow or new mode to the one data shape (moduledoc) of the row the
  topic reads as: in shadow the entity row (rows written while the topic was old), in new the record's own row
  (any older shape, lane G's or lane H's), or the entity row where a new-mode read would take it back. Only records
  missing or not already that data are written, so a second run writes nothing. Returns the topics written.
  """
  @spec backfill(term) :: {:ok, [String.t()]} | {:error, term}
  def backfill(store) do
    rows = entities(store)
    modes = modes(store)
    recs = records(store)
    marks = if recs == %{}, do: %{}, else: markers(store)
    core = core_host()

    todo =
      for {t, m} <- modes,
          m != "old",
          row = backfill_row(m, rows[t], recs[t], Map.get(marks, t, 0), core),
          recs[t] == nil or recs[t].data != home_data(row, recs[t].data, core),
          into: %{},
          do: {t, row}

    case put_records(store, todo, modes, recs) do
      :ok -> {:ok, todo |> Map.keys() |> Enum.sort()}
      e -> e
    end
  end

  defp backfill_row("shadow", row, _rec, _mark, _core), do: row

  defp backfill_row("new", row, %Record{} = rec, mark, core) do
    case record_row(rec, core) do
      nil -> nil
      rrow -> if(is_map(row) and rec.seq <= mark and row != rrow, do: row, else: rrow)
    end
  end

  defp backfill_row("new", row, nil, _mark, _core), do: row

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
    do: Shadow.run(@rec, topic, row || @live, fn -> stored_row(store, topic) || row || @live end)

  defp read(store, topic, row, "new") do
    case Store.get(store, @rec, topic, "wanted") do
      %Record{} = r -> read_record(store, topic, r, row)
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

  defp take_back_row(store, %Record{} = rec, old, mark), do: take_back(store, rec, old, mark) || old

  defp take_back_row(_store, nil, old, _mark), do: old

  defp record_row(r, core \\ core_host())
  defp record_row(%Record{state: "active", data: %{} = d}, core), do: home_row(d, core)
  defp record_row(_, _core), do: nil

  defp read_record(store, topic, r, row), do: take_back(store, r, row, marker(store, topic)) || row || @live

  defp catalog_record_row(%Record{state: "active", data: %{"row" => %{"home" => h}, "home" => h}} = r),
    do: record_row(r)

  defp catalog_record_row(%Record{state: "active", data: %{"owner" => _} = d} = r) when not is_map_key(d, "row"),
    do: record_row(r)

  defp catalog_record_row(_), do: nil

  defp stored_row(store, topic) do
    record_row(Store.get(store, @rec, topic, "wanted"))
  rescue
    e -> Polianka.Safe.fallback(:catalog_stored_row, :error, e, nil)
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

  # Only a record that is a catalog row (its row stamp current, or this adapter's first shape) is handed back: a lane H
  # home decision the catalog was not written from (a move, Lili) decides nothing in old mode, where the catalog is
  # the truth (`Polianka.TopicLink.HomeBackfill` brings such a record back in step, rule 4 rebuilds the catalog).
  defp give_back(store, %Record{seq: s} = r, row, mark) do
    case catalog_record_row(r) do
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
      fields = [owner: Switch.owner(r.id), topic: r.id, data: home_data(row, r.data), expect: r.version]

      case Store.want(store, "hub", @rec, r.id, fields) do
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

  # the want of topic `t`'s record for row `r`: none in old mode or when the record already is that data
  defp record_op(_t, _r, "old", _rec, _core), do: []

  defp record_op(t, r, _mode, nil, core),
    do: [{:want, @rec, t, %{owner: Switch.owner(t), topic: t, data: home_data(r, nil, core), expect: 0}}]

  defp record_op(t, r, _mode, %Record{} = rec, core) do
    case home_data(r, rec.data, core) do
      same when same == rec.data -> []
      data -> [{:want, @rec, t, %{owner: Switch.owner(t), topic: t, data: data, expect: rec.version}}]
    end
  end

  # records first, then the entity: a failed record write in new mode fails the put, in shadow it is logged. Each
  # want is a compare-and-set on the version its data was computed from; a conflict (a lane H write in between)
  # recomputes from the records as they are now and tries again.
  defp put_records(store, rows, modes, recs, tries \\ @cas_tries) do
    core = core_host()

    ops = Enum.flat_map(rows, fn {t, r} -> record_op(t, r, Map.get(modes, t, "old"), recs[t], core) end)

    new? = Enum.any?(rows, fn {t, _} -> Map.get(modes, t) == "new" end)

    case ops == [] or Store.write(store, "hub", ops) do
      true -> :ok
      {:ok, _} -> :ok
      {:error, {_i, {:conflict, _}}} when tries > 1 -> put_records(store, rows, modes, records(store), tries - 1)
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
        stored_row(store, topic) == nil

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
