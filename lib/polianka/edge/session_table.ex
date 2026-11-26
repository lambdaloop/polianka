defmodule Polianka.Edge.SessionTable do
  @moduledoc """
  Single writer of session rows (step 10, flag `:session_table`): public ETS `:edge_sessions` (`{sid, row}`,
  read_concurrency) and, when started with `:db`, runtime.db rows `s:<sid>` plus `session_index` in a debounced
  batch. In the shadow phase the runtime keeps its own `st.sessions`, mirrors every put here with `shadow_put/1`
  and `parity/1` lists the rows that differ. Readers use `get/1` and `all/0` and never call the process.
  """
  use GenServer, restart: :temporary
  require Logger
  alias Polianka.EdgeStore

  @table :edge_sessions
  @flush_ms 500
  @vsn 1

  def table, do: @table

  def get(sid) do
    case safe_lookup(sid) do
      [{_, r}] -> r
      _ -> nil
    end
  end
  def all, do: if(:ets.whereis(@table) == :undefined, do: %{}, else: Map.new(:ets.tab2list(@table)))
  def sessions(topic), do: for({_, %{"topic" => ^topic} = r} <- :ets.tab2list(@table), into: %{}, do: {r["id"], r})

  defp safe_lookup(sid), do: if(:ets.whereis(@table) == :undefined, do: [], else: :ets.lookup(@table, sid))

  @doc "Mirror one runtime put while the flag is on (the flag is read from the `_edge` flag topic)."
  def shadow_put(row) do
    if Polianka.Flags.on?("_edge", :session_table), do: put(row), else: :off
  end

  @doc "Write a row; returns `:ok` after the ETS row is visible."
  def put(row, name \\ __MODULE__) do
    case ensure(name) do
      {:ok, pid} -> GenServer.call(pid, {:put, row}, 5_000)
      err -> err
    end
  catch
    :exit, e -> {:error, {:exit, e}}
  end

  @doc "Rows where `sessions` (the runtime map) and the table differ."
  def parity(sessions) do
    diffs = for {sid, s} <- sessions, get(sid) != s, do: %{"id" => sid, "why" => if(get(sid) == nil, do: "missing", else: "differs")}
    extra = for {sid, _} <- all(), not Map.has_key?(sessions, sid), do: %{"id" => sid, "why" => "extra"}
    %{checked: map_size(sessions), diffs: diffs ++ extra}
  end

  @doc "Load rows persisted in `db` (index + rows), same layout as the runtime's."
  def load(db) do
    case EdgeStore.kv_get(db, "session_index") do
      ids when is_list(ids) -> for id <- ids, is_map(r = EdgeStore.kv_get(db, "s:" <> id)), into: %{}, do: {id, r}
      _ -> %{}
    end
  end

  defp ensure(name) do
    case Process.whereis(name) do
      pid when is_pid(pid) -> {:ok, pid}
      nil ->
        case DynamicSupervisor.start_child(Polianka.Edge.Topics, {__MODULE__, name: name}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          other -> {:error, other}
        end
    end
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    db = opts[:db]
    rows = if db, do: load(db), else: %{}
    Enum.each(rows, fn {sid, r} -> :ets.insert(@table, {sid, r}) end)
    {:ok, %{db: db, dirty: MapSet.new(), index?: false, ref: nil}}
  end

  @impl true
  def handle_call({:put, %{"id" => sid} = row}, _from, st) do
    new? = :ets.insert_new(@table, {sid, row})
    unless new?, do: :ets.insert(@table, {sid, row})
    {:reply, :ok, arm(%{st | dirty: MapSet.put(st.dirty, sid), index?: st.index? or new?})}
  end

  def handle_call(:flush, _from, st), do: {:reply, :ok, flush(st)}

  @impl true
  def handle_info(:flush, st), do: {:noreply, flush(%{st | ref: nil})}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_, st), do: flush(st)

  defp arm(%{db: nil} = st), do: st
  defp arm(%{ref: nil} = st), do: %{st | ref: Process.send_after(self(), :flush, @flush_ms)}
  defp arm(st), do: st

  defp flush(%{db: nil} = st), do: st
  defp flush(%{dirty: d, index?: i} = st) do
    if MapSet.size(d) == 0 and not i do
      st
    else
      rows = for sid <- d, [{_, r}] <- [:ets.lookup(@table, sid)], do: {"s:" <> sid, r}
      pairs = if i, do: [{"session_index", Enum.map(:ets.tab2list(@table), &elem(&1, 0))} | rows], else: rows

      case EdgeStore.kv_put_many(st.db, pairs) do
        :ok -> %{st | dirty: MapSet.new(), index?: false}
        {:error, e} -> Logger.error("session table: rows not saved, retrying: #{inspect(e)}"); arm(st)
      end
    end
  end
end
