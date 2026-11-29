defmodule Polianka.Edge.SessionTable do
  @moduledoc """
  Single writer of session rows (step 10). One process per edge node owns a public ETS table (`{sid, row}`,
  read_concurrency) and the persisted rows in runtime.db (kv `s:<sid>` plus `session_index`, written in a debounced
  batch). Readers use `get/2`, `all/1` and `sessions/2` straight on the table and never call the process;
  `put/2` returns once the ETS row is visible, so a caller-side fast lane never reads a row the writer has not seen.
  Under a node (`inst:` option) the process and the table carry the same name, `table_for(inst)`.

  The disk is never touched inside the process: a flush hands each topic's dirty rows to that topic's own writer
  (one in flight per topic, so a topic's writes stay in order and carry its latest rows), and the index to a lane
  of its own. A slow or failing write of one topic holds neither a `put/2` nor another topic's write; a failed
  lane puts its rows back and is retried. Option `:writer` (`fn db, pairs -> :ok | {:error, e} end`) replaces the
  database write, for tests.
  """
  use GenServer, restart: :temporary
  require Logger
  alias Polianka.EdgeStore

  @flush_ms 500
  @vsn 3

  defmodule State do
    @moduledoc false
    @enforce_keys [:tab]
    defstruct [:tab, :db, :ref, :writer, vsn: 3, dirty: MapSet.new(), index?: false, lanes: %{}, waiters: []]
  end

  @doc "Table (and process) name of the edge node `inst`."
  # credo:disable-for-next-line
  def table_for(inst) when is_atom(inst), do: :"edge sessions #{inst}"

  @doc "Table of a named or pid edge, nil when it is not running."
  def table_of(server) do
    with inst when not is_nil(inst) <- Polianka.Edge.Router.inst(server),
         tab = table_for(inst),
         ref when ref != :undefined <- :ets.whereis(tab) do
      tab
    else
      _ -> nil
    end
  end

  def get(nil, _sid), do: nil

  def get(tab, sid) do
    case :ets.lookup(tab, sid) do
      [{_, r}] -> r
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def all(nil), do: %{}

  def all(tab) do
    Map.new(:ets.tab2list(tab))
  rescue
    ArgumentError -> %{}
  end

  def sessions(tab, topic),
    do: for({_, %{} = r} <- :ets.tab2list(tab), (r["topic"] || "") == (topic || ""), into: %{}, do: {r["id"], r})

  @doc "Write a row; returns `:ok` after the ETS row is visible."
  def put(pid, row), do: GenServer.call(pid, {:put, row}, 5_000)

  @doc "Replace row `sid` by `fun.(row)` (no-op when it does not exist). The caller is the only writer, so read-modify-write is safe."
  def update(pid, tab, sid, fun) do
    case get(tab, sid) do
      nil -> :ok
      row -> put(pid, fun.(row))
    end
  end

  @doc """
  Merge `attrs` into row `sid` inside the table process: the read and the write cannot interleave with another
  writer (a boot task and the edge both updating one row used to lose one of the two updates). `{:ok, row}` or `:missing`.
  """
  def merge(pid, sid, attrs), do: GenServer.call(pid, {:merge, sid, attrs}, 5_000)

  @doc "Persist pending rows now."
  def flush(pid), do: GenServer.call(pid, :flush, 15_000)

  @doc "Load rows persisted in `db`: `{rows, legacy?}` (legacy = the pre-index single blob)."
  def load(db) do
    case EdgeStore.kv_get(db, "session_index") do
      ids when is_list(ids) ->
        {for(id <- ids, is_map(r = EdgeStore.kv_get(db, "s:" <> id)), into: %{}, do: {id, r}), false}

      _ ->
        {EdgeStore.kv_get(db, "sessions") || %{}, true}
    end
  end

  def start_link(opts) do
    case opts[:inst] do
      nil -> GenServer.start_link(__MODULE__, opts)
      inst -> GenServer.start_link(__MODULE__, Keyword.put(opts, :table, table_for(inst)), name: table_for(inst))
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    tab = Keyword.fetch!(opts, :table)
    :ets.new(tab, [:named_table, :public, :set, read_concurrency: true])
    db = opts[:db] || if(opts[:inst], do: Polianka.Edge.Node.Env.get(opts[:inst]).db)

    {rows, legacy?} =
      cond do
        is_map(opts[:rows]) -> {opts[:rows], true}
        db -> load(db)
        true -> {%{}, false}
      end

    Enum.each(rows, fn {sid, r} -> :ets.insert(tab, {sid, r}) end)

    st = %State{
      tab: tab,
      db: db,
      writer: opts[:writer],
      dirty: if(legacy?, do: MapSet.new(Map.keys(rows)), else: MapSet.new()),
      index?: legacy?
    }

    {:ok, if(legacy?, do: arm(st), else: st)}
  end

  @impl true
  def handle_call({:put, %{"id" => sid} = row}, _from, st), do: {:reply, :ok, store_row(st, sid, row)}

  def handle_call({:merge, sid, attrs}, _from, st) do
    case :ets.lookup(st.tab, sid) do
      [{_, row}] ->
        # attrs may be a fun of the row, for an update that depends on what the row holds right now
        attrs = if is_function(attrs, 1), do: attrs.(row), else: attrs
        row = Map.merge(row, attrs)
        {:reply, {:ok, row}, store_row(st, sid, row)}

      _ ->
        {:reply, :missing, st}
    end
  end

  def handle_call(:flush, _from, %{db: nil} = st), do: {:reply, :ok, st}

  # persist now: the reply waits for the lanes, never the process
  def handle_call(:flush, from, st) do
    st = dispatch(st)

    if idle?(st),
      do: {:reply, :ok, st},
      else: {:noreply, %{st | waiters: [from | st.waiters]}}
  end

  defp store_row(st, sid, row) do
    new? = :ets.insert_new(st.tab, {sid, row})
    unless new?, do: :ets.insert(st.tab, {sid, row})
    arm(%{st | dirty: MapSet.put(st.dirty, sid), index?: st.index? or new?})
  end

  @impl true
  def handle_info(:flush, st), do: {:noreply, dispatch(%{st | ref: nil})}

  def handle_info({:lane, key, pid, res}, st) do
    case st.lanes do
      %{^key => {^pid, mon, sids}} ->
        Process.demonitor(mon, [:flush])
        {:noreply, st |> Map.update!(:lanes, &Map.delete(&1, key)) |> landed(key, sids, res)}

      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:DOWN, mon, :process, _, why}, st) do
    case Enum.find(st.lanes, fn {_, {_, m, _}} -> m == mon end) do
      {key, {_, _, sids}} ->
        {:noreply, st |> Map.update!(:lanes, &Map.delete(&1, key)) |> landed(key, sids, {:error, why})}

      nil ->
        {:noreply, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_, %{db: nil}), do: :ok

  def terminate(_, st) do
    st = drain(st)
    pairs = pairs(st, st.dirty) ++ index_pair(st)
    if pairs != [], do: write(st, pairs)
    :ok
  end

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, migrate(Map.from_struct(st))}
  def code_change(_old, %{} = st, _extra), do: {:ok, migrate(st)}

  defp migrate(st), do: State |> struct(Map.put(st, :vsn, @vsn)) |> Map.update!(:lanes, &(&1 || %{}))

  defp arm(%{db: nil} = st), do: st
  defp arm(%{ref: nil} = st), do: %{st | ref: Process.send_after(self(), :flush, @flush_ms)}
  defp arm(st), do: st

  defp pending?(st), do: MapSet.size(st.dirty) > 0 or st.index?
  defp idle?(st), do: st.lanes == %{} and not pending?(st)

  # Start a write for every topic that has dirty rows and no write in flight, and for the index. Rows of a topic
  # that is mid-write stay dirty: its next write carries whatever the table holds by then.
  defp dispatch(%{db: nil} = st), do: st

  defp dispatch(st) do
    {rows, gone} = dirty_rows(st)
    st = %{st | dirty: MapSet.difference(st.dirty, MapSet.new(gone))}
    st = rows |> Enum.group_by(&elem(&1, 0)) |> Enum.reduce(st, &topic_lane/2)

    if st.index? and not Map.has_key?(st.lanes, :index),
      do: lane(%{st | index?: false}, :index, index_pair(st), MapSet.new()),
      else: st
  end

  # {topic, sid, row} of the dirty sids still in the table, and the dirty sids that are gone
  defp dirty_rows(st) do
    looked = for sid <- st.dirty, do: {sid, :ets.lookup(st.tab, sid)}
    rows = for {sid, [{_, r}]} <- looked, do: {r["topic"] || "", sid, r}
    {rows, for({sid, []} <- looked, do: sid)}
  end

  # a sid already being written by another lane (its topic changed meanwhile) stays dirty until that lane has landed,
  # so two lanes never race with different versions of one row
  defp topic_lane({topic, rows}, st) do
    held = for {_, _, sids} <- Map.values(st.lanes), sid <- sids, into: MapSet.new(), do: sid
    rows = Enum.reject(rows, fn {_, sid, _} -> MapSet.member?(held, sid) end)

    if Map.has_key?(st.lanes, {:topic, topic}) or rows == [] do
      st
    else
      sids = MapSet.new(rows, &elem(&1, 1))
      pairs = for {_, sid, r} <- rows, do: {"s:" <> sid, r}
      lane(%{st | dirty: MapSet.difference(st.dirty, sids)}, {:topic, topic}, pairs, sids)
    end
  end

  defp lane(st, key, pairs, sids) do
    parent = self()
    {writer, db} = {st.writer || (&write_locked/2), st.db}

    {pid, mon} =
      spawn_monitor(fn ->
        res =
          try do
            writer.(db, pairs)
          catch
            kind, e -> {:error, {kind, e}}
          end

        send(parent, {:lane, key, self(), res})
      end)

    %{st | lanes: Map.put(st.lanes, key, {pid, mon, sids})}
  end

  defp landed(st, key, sids, :ok) do
    unless key == :index, do: Polianka.Edge.SessionParity.sample(st.db, st.tab, sids)
    st = if st.waiters != [], do: dispatch(st), else: st
    st |> rearm() |> release(false)
  end

  defp landed(st, key, sids, res) do
    Logger.error("session table: #{inspect(key)} not saved, retrying: #{inspect(res)}")
    st = if key == :index, do: %{st | index?: true}, else: %{st | dirty: MapSet.union(st.dirty, sids)}
    st |> rearm() |> release(true)
  end

  defp rearm(st), do: if(pending?(st), do: arm(st), else: st)

  # flush callers are answered once no lane is in flight and nothing is left (or a lane failed: it retries on its own)
  defp release(%{lanes: l} = st, failed?) when l == %{} do
    if st.waiters != [] and (failed? or not pending?(st)) do
      Enum.each(st.waiters, &GenServer.reply(&1, :ok))
      %{st | waiters: []}
    else
      st
    end
  end

  defp release(st, _), do: st

  defp pairs(st, sids), do: for(sid <- sids, [{_, r}] <- [:ets.lookup(st.tab, sid)], do: {"s:" <> sid, r})

  defp index_pair(%{index?: true} = st), do: [{"session_index", Enum.map(:ets.tab2list(st.tab), &elem(&1, 0))}]
  defp index_pair(_), do: []

  # the lanes of a stopping table: wait for them, put the rows of a failed one back
  defp drain(st) do
    Enum.reduce(st.lanes, %{st | lanes: %{}}, fn {key, {pid, mon, sids}}, st ->
      receive do
        {:lane, ^key, ^pid, :ok} ->
          Process.demonitor(mon, [:flush])
          st

        {:lane, ^key, ^pid, _} ->
          Process.demonitor(mon, [:flush])
          requeue(st, key, sids)

        {:DOWN, ^mon, :process, _, _} ->
          requeue(st, key, sids)
      after
        5_000 ->
          Process.exit(pid, :kill)
          Process.demonitor(mon, [:flush])
          requeue(st, key, sids)
      end
    end)
  end

  defp requeue(st, :index, _), do: %{st | index?: true}
  defp requeue(st, _, sids), do: %{st | dirty: MapSet.union(st.dirty, sids)}

  defp write(st, pairs), do: (st.writer || (&write_locked/2)).(st.db, pairs)

  # lanes share one sqlite connection: the transactions must not interleave
  defp write_locked(db, pairs),
    do: :global.trans({{__MODULE__, db}, self()}, fn -> EdgeStore.kv_put_many(db, pairs) end, [node()])
end
