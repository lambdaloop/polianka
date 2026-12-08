defmodule Polianka.TopicLink.Catalog do
  @moduledoc """
  Who owns a topic, one entity per topic: kind `topic_owner`, id = topic, all under the entity topic
  `hub:owners` (so a topic export, which copies a topic's own entities, never carries them).

  Data: `%{"owner" => "live" | "topic_node", "home", "window_epoch", "node_epoch", "head_seq", "moved_at"}`.
  No row means `owner = live`, so nothing changes until the migration writes rows.

  `decide/3` is the whole rule for what a topic node's `hello` means (S3), `reconcile/4` applies its verdict.

  Records: a write writes the `topic_home` wanted record (writer `hub`, owner `node:<topic>`) and a read returns the
  record's row (the entity row when no record was written yet, a topic not touched since the records path took
  over). `version/1` and `since/3` give the node a cursor over the records. The migration window stays an entity.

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
  data with neither (lane H's first shape) is derived from `"home"`. `backfill/1` rewrites both into this shape.
  Every record write here is a compare-and-set on the version it was computed from (`expect:`), retried on a
  conflict.
  """
  require Logger

  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.Records.{Record, Store, Switch}
  alias Polianka.TopicLink.Forward

  @kind "topic_owner"
  @bucket "hub:owners"
  @window_kind "migration_window"
  @states ~w(idle preflight frozen closing draining exporting flipped smoke done rolling_back rolled_back aborted)
  @live %{"owner" => "live", "window_epoch" => 0}
  @rec "topic_home"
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

    read!(store, topic, row)
  end

  @doc "Like `get!/2`: kept for callers that must not write (a read writes nothing now). A records side that fails raises."
  def peek!(store, topic), do: get!(store, topic)

  @doc "Like `all/1` but a store that fails raises."
  def all!(store) do
    case Reader.entities(store, @kind, @bucket) do
      rows when is_list(rows) -> read_all(Map.new(rows), records!(store))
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

  @doc "Write many owner rows (`%{topic => row}`, their records first) plus, optionally, the window row."
  @spec put_many(term, %{String.t() => map}, map | nil) :: :ok | {:error, term}
  def put_many(store, rows, window \\ nil), do: write_rows(store, rows, window, 120_000)

  # the rows live in their records only; the window row stays an entity
  defp write_rows(store, rows, window, timeout, recs \\ nil) do
    with :ok <- put_records(store, rows, recs || records(store)) do
      res =
        if window,
          do: EventStore.entity_put_many(store, [{@window_kind, "window", @bucket, window}], timeout),
          else: :ok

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
      rows when is_list(rows) -> read_all(Map.new(rows), records(store))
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

  @doc """
  Bring the `topic_home` record of every topic to the one data shape (moduledoc) of the row the topic reads as: the
  record's own row (any older shape, lane G's or lane H's), or the entity row of a topic with no record yet. Only
  records missing or not already that data are written, so a second run writes nothing. Returns the topics written.
  """
  @spec backfill(term) :: {:ok, [String.t()]} | {:error, term}
  def backfill(store) do
    recs = records!(store)
    core = core_host()

    todo =
      for {t, row} <- read_all(entity_rows(store), recs, core),
          recs[t] == nil or recs[t].data != home_data(row, recs[t].data, core),
          into: %{},
          do: {t, row}

    case put_records(store, todo, recs) do
      :ok -> {:ok, todo |> Map.keys() |> Enum.sort()}
      e -> e
    end
  end

  defp entity_rows(store) do
    case Reader.entities(store, @kind, @bucket) do
      rows when is_list(rows) -> Map.new(rows)
      e -> raise "owner catalog unreadable: #{inspect(e, limit: 5)}"
    end
  end

  # `get/2` never raises: a records side it cannot read leaves the entity row
  defp read(store, topic, row) do
    read!(store, topic, row)
  rescue
    e ->
      Logger.warning("owner catalog: records unreadable, reading entities: #{Exception.message(e)}")
      row || @live
  end

  defp read!(store, topic, row), do: record_row(Store.get(store, @rec, topic, "wanted")) || row || @live

  # the record's row, else the entity row (a topic with no record yet)
  defp read_all(rows, recs, core \\ core_host()) do
    topics = Enum.uniq(Map.keys(rows) ++ Map.keys(recs))

    Map.new(topics, fn t -> {t, record_row(recs[t], core) || rows[t]} end)
    |> Map.reject(fn {_, r} -> r == nil end)
  end

  defp record_row(r, core \\ core_host())
  defp record_row(%Record{state: "active", data: %{} = d}, core), do: home_row(d, core)
  defp record_row(_, _core), do: nil

  defp stored_row(store, topic) do
    record_row(Store.get(store, @rec, topic, "wanted"))
  rescue
    e -> Polianka.Safe.fallback(:catalog_stored_row, :error, e, nil)
  end

  # every topic_home wanted record, `%{topic => record}` (none when the records side cannot be read)
  defp records(store) do
    records!(store)
  rescue
    e ->
      Logger.warning("owner catalog: records unreadable: #{Exception.message(e)}")
      %{}
  end

  defp records!(store), do: Map.new(Store.list(store, kinds: [@rec], half: "wanted"), &{&1.id, &1})

  # the want of topic `t`'s record for row `r`: none when the record already is that data
  defp record_op(t, r, nil, core),
    do: [{:want, @rec, t, %{owner: Switch.owner(t), topic: t, data: home_data(r, nil, core), expect: 0}}]

  defp record_op(t, r, %Record{} = rec, core) do
    case home_data(r, rec.data, core) do
      same when same == rec.data -> []
      data -> [{:want, @rec, t, %{owner: Switch.owner(t), topic: t, data: data, expect: rec.version}}]
    end
  end

  # a failed record write fails the put. Each want is a compare-and-set on the version its data was computed from;
  # a conflict (a lane H write in between) recomputes from the records as they are now and tries again.
  defp put_records(store, rows, recs, tries \\ @cas_tries) do
    core = core_host()
    ops = Enum.flat_map(rows, fn {t, r} -> record_op(t, r, recs[t], core) end)

    case ops == [] or Store.write(store, "hub", ops) do
      true -> :ok
      {:ok, _} -> :ok
      {:error, {_i, {:conflict, _}}} when tries > 1 -> put_records(store, rows, records(store), tries - 1)
      e -> {:error, {:records, e}}
    end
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
