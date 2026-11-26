defmodule Polianka.Edge.SessionTable do
  @moduledoc """
  Single writer of session rows (step 10). One process per edge node owns a public ETS table (`{sid, row}`,
  read_concurrency) and the persisted rows in runtime.db (kv `s:<sid>` plus `session_index`, written in a debounced
  batch). Readers use `get/2`, `all/1` and `sessions/2` straight on the table and never call the process;
  `put/2` returns once the ETS row is visible, so a caller-side fast lane never reads a row the writer has not seen.
  Under a node (`inst:` option) the process and the table carry the same name, `table_for(inst)`.
  """
  use GenServer, restart: :temporary
  require Logger
  alias Polianka.EdgeStore

  @flush_ms 500
  @vsn 2

  defmodule State do
    @moduledoc false
    @enforce_keys [:tab]
    defstruct [:tab, :db, :ref, vsn: 2, dirty: MapSet.new(), index?: false]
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
      dirty: if(legacy?, do: MapSet.new(Map.keys(rows)), else: MapSet.new()),
      index?: legacy?
    }

    {:ok, if(legacy?, do: arm(st), else: st)}
  end

  @impl true
  def handle_call({:put, %{"id" => sid} = row}, _from, st) do
    new? = :ets.insert_new(st.tab, {sid, row})
    unless new?, do: :ets.insert(st.tab, {sid, row})
    {:reply, :ok, arm(%{st | dirty: MapSet.put(st.dirty, sid), index?: st.index? or new?})}
  end

  def handle_call(:flush, _from, st), do: {:reply, :ok, flush_now(st)}

  @impl true
  def handle_info(:flush, st), do: {:noreply, flush_now(%{st | ref: nil})}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_, st), do: flush_now(st)

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}

  defp arm(%{db: nil} = st), do: st
  defp arm(%{ref: nil} = st), do: %{st | ref: Process.send_after(self(), :flush, @flush_ms)}
  defp arm(st), do: st

  defp flush_now(%{db: nil} = st), do: st

  defp flush_now(%{dirty: d, index?: i} = st) do
    if MapSet.size(d) == 0 and not i do
      st
    else
      rows = for sid <- d, [{_, r}] <- [:ets.lookup(st.tab, sid)], do: {"s:" <> sid, r}
      pairs = if i, do: [{"session_index", Enum.map(:ets.tab2list(st.tab), &elem(&1, 0))} | rows], else: rows

      case EdgeStore.kv_put_many(st.db, pairs) do
        :ok ->
          Polianka.Edge.SessionParity.sample(st.db, st.tab, d)
          %{st | dirty: MapSet.new(), index?: false}

        {:error, e} ->
          Logger.error("session table: rows not saved, retrying: #{inspect(e)}")
          arm(st)
      end
    end
  end
end
