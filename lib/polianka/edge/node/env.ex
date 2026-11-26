defmodule Polianka.Edge.Node.Env do
  @moduledoc """
  What every process of an edge node shares (step 10): the opened runtime.db handle, the node's start options, and
  the mirror ETS table (`Runtime.Mirror`) that fast-lane callers read without a process call.

  It also owns the full autonomy map. Each topic edge holds only its own topic's slice and persists a change through
  `put_autonomy/3`, which serializes the writes of the legacy blob and the per-topic slice keys, and refreshes the
  mirror's `:base` for the fast lane. The process closes the db handle when the node stops (it is the last child to
  stop, after the session table's final flush).
  """
  use GenServer

  @vsn 2
  require Logger
  alias Polianka.Edge.Commands.Autonomy
  alias Polianka.Edge.Runtime.{Mirror, Sessions}
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore

  # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
  def name(inst), do: Module.concat(inst, Env)

  def start_link({inst, opts}), do: GenServer.start_link(__MODULE__, {inst, opts}, name: name(inst))

  @doc "`%{o: opts, db: handle, root: dir}` of node `inst` (read from the mirror, no call)."
  @spec get(atom) :: %{o: keyword, db: term, root: String.t()}
  def get(inst), do: Mirror.mget(Mirror.mirror_table(inst), :env)

  @doc "The full autonomy map (all topics)."
  @spec autonomy(atom) :: map
  def autonomy(inst), do: (Mirror.mget(Mirror.mirror_table(inst), :base) || %{autonomy: %{}}).autonomy

  @doc "The autonomy map reduced to `topic`'s slice, in the full map's shape."
  @spec autonomy(atom, String.t()) :: map
  def autonomy(inst, topic), do: Autonomy.merge(%{}, %{topic => Autonomy.slice(autonomy(inst), topic)})

  @doc """
  A `TopicEdge.State` for a process of node `inst` (called from that process): the shared handles, the full autonomy
  map unless `extra` says otherwise, `server` = the caller. Topic edges pass `topic:` and their own autonomy slice.
  """
  @spec base_st(atom, map) :: Polianka.Edge.TopicEdge.State.t()
  def base_st(inst, extra \\ %{}) do
    env = get(inst)
    stab = SessionTable.table_for(inst)

    %{
      o: env.o,
      db: env.db,
      root: env.root,
      stab: stab,
      stab_pid: stab,
      autonomy: autonomy(inst),
      mirror: Mirror.mirror_table(inst),
      server: self(),
      inst: inst,
      topic: ""
    }
    |> Map.merge(extra)
    |> Polianka.Edge.TopicEdge.State.new()
  end

  @doc "Replace `topic`'s autonomy slice (level and pause_all record) and persist it."
  @spec put_autonomy(atom, String.t(), map) :: :ok
  def put_autonomy(inst, topic, slice), do: GenServer.call(name(inst), {:put_autonomy, topic, slice}, 15_000)

  defmodule State do
    @moduledoc false
    @enforce_keys [:inst, :db, :tab]
    defstruct [:inst, :db, :tab, vsn: 2]
  end

  @impl true
  def init({inst, opts}) do
    root = Keyword.fetch!(opts, :root)
    File.mkdir_p!(root)
    # trap exits so terminate/2 closes the sqlite handle (a restart would otherwise hit 'database is locked')
    Process.flag(:trap_exit, true)
    db = EdgeStore.open(opts[:db] || Path.join(root, "runtime.db"))
    migrate_runtime_keys(db)
    tab = :ets.new(Mirror.mirror_table(inst), [:named_table, :public, :set, read_concurrency: true])
    Mirror.mput(tab, :env, %{o: opts, db: db, root: root})
    Mirror.mput(tab, :base, %{o: opts, autonomy: Sessions.load_autonomy(db)})
    {:ok, %State{inst: inst, db: db, tab: tab}}
  end

  @impl true
  def handle_call({:put_autonomy, topic, slice}, _from, st) do
    base = Mirror.mget(st.tab, :base)
    full = base.autonomy |> drop_topic(topic) |> Autonomy.merge(%{topic => slice})
    topics = Autonomy.topics(full)
    r = persist(st.db, full, topic, Autonomy.slice(full, topic), topics)
    Mirror.mput(st.tab, :base, %{base | autonomy: full})
    {:reply, r, st}
  end

  @impl true
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_, st), do: EdgeStore.close(st.db)

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}

  # the legacy blob (rollback safe) plus one key per topic, so a topic's change rewrites only its own row on read
  defp persist(db, full, topic, slice, topics) do
    with :ok <- EdgeStore.kv_put(db, "autonomy", full),
         :ok <- EdgeStore.kv_put(db, Autonomy.key(topic), slice) do
      EdgeStore.kv_put(db, "autonomy_topics", topics)
    end
  end

  defp drop_topic(auto, topic),
    do:
      auto |> Map.update("topics", %{}, &Map.delete(&1, topic)) |> Map.update("pause_all", %{}, &Map.delete(&1, topic))

  # runtime.db keeps one row per session ("s:<id>") and an index of ids. A db from before that keeps every
  # session in one "sessions" blob: read once, and every row is migrated on the first flush.
  # kv "runtimes"/"locks" belonged to the retired TS hand-over: log topics that were not Elixir-run, then blank both
  defp migrate_runtime_keys(db) do
    case EdgeStore.kv_get(db, "runtimes") do
      %{} = m when map_size(m) > 0 ->
        odd = for {t, r} <- m, r != "elixir", do: "#{t}=#{r}"

        if odd != [],
          do: Logger.warning("edge runtime: dropping retired runtime flags (now all Elixir): #{Enum.join(odd, ", ")}")

        EdgeStore.kv_put_many(db, [{"runtimes", %{}}, {"locks", %{}}])

      _ ->
        :ok
    end
  end
end
