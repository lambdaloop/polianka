defmodule Polianka.Records.ReconcilerKit do
  @moduledoc """
  Test kit for reconcilers and `Polianka.Records.Runner` (spec c14 day-0 contract).

    * `start_store/1`: an in-memory `{:conn, db}` store, or (`:event_store`) a real event store in a temp dir. A
      `{:conn, db}` handle is one connection: keep concurrent writers (a running runner plus the test) on the event
      store backend.
    * `start_runner/2`: a supervised runner around `Fake` (or any reconciler via `reconciler:`), fast test timers.
    * `await_seen/5`, `await_request_state/5`: wait for the owner's answer, return the record.
    * Faults: `drop_hints/1` (as `hint_filter:`), `crash/3`, `slow/3`, plus `calls/2` and `overlaps/1` to check what
      ran.

  `Fake` is a toy reconciler: the "world" is a map in an agent. A wanted record's `data` is copied into the world
  (seen `"ok"`, reason `"applied v<N>"`), an ending record is removed (seen `"gone"`); a request is answered `done`
  (reason `"delivered"`) unless its data has `"fail" => reason`, then `failed` with that reason.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1, start_supervised!: 2, on_exit: 1]

  alias Polianka.Records.{Runner, Sql, Store}

  defmodule Fake do
    @moduledoc "Toy reconciler driven by `Polianka.Records.ReconcilerKit` (state: the kit agent)."
    use Polianka.Records.Reconciler

    alias Polianka.Records.Record

    @impl true
    def fetch(key, agent) do
      faults = Agent.get_and_update(agent, &enter(&1, key))
      if faults.delay > 0, do: Process.sleep(faults.delay)

      try do
        if faults.crash, do: raise("injected crash of #{inspect(key)}")
        {:ok, Agent.get(agent, &Map.get(&1.world, key))}
      after
        Agent.update(agent, fn st -> %{st | in_flight: Map.update(st.in_flight, key, 0, &(&1 - 1))} end)
      end
    end

    @impl true
    def reconcile(%Record{half: "request"} = r, _actual, agent) do
      key = {r.kind, r.id}
      log(agent, key, r.state)

      case r.data do
        %{"fail" => why} ->
          {:advance, "failed", why}

        _ ->
          Agent.update(agent, &put_in(&1.world[key], :done))
          {:advance, "done", "delivered"}
      end
    end

    def reconcile(%{wanted: %Record{} = w}, actual, agent) do
      key = {w.kind, w.id}
      log(agent, key, w.version)

      cond do
        Record.ending?(w) ->
          Agent.update(agent, fn st -> %{st | world: Map.delete(st.world, key)} end)
          {:seen, "gone", "cleaned up", %{}}

        actual == {:ok, w.data} ->
          {:ok, "matches v#{w.version}"}

        true ->
          Agent.update(agent, &put_in(&1.world[key], w.data))
          {:ok, "applied v#{w.version}"}
      end
    end

    defp enter(st, key) do
      left = Map.get(st.crash, key, 0)
      n = Map.get(st.in_flight, key, 0) + 1
      overlaps = if n > 1, do: [key | st.overlaps], else: st.overlaps
      faults = %{crash: left > 0, delay: Map.get(st.delay, key, 0)}

      {faults,
       %{
         st
         | crash: Map.put(st.crash, key, max(left - 1, 0)),
           in_flight: Map.put(st.in_flight, key, n),
           overlaps: overlaps
       }}
    end

    defp log(agent, key, what), do: Agent.update(agent, fn st -> %{st | calls: [{key, what} | st.calls]} end)
  end

  @doc "A fresh store: `:conn` (in-memory exqlite, default) or `:event_store` (call from a test process)."
  def start_store(backend \\ :conn)

  def start_store(:conn) do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Sql.create!(db)
    {:conn, db}
  end

  def start_store(:event_store) do
    dir = Path.join(System.tmp_dir!(), "rec_kit_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    # one atom per test store, test-only
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = Module.concat(__MODULE__, "Store#{System.unique_integer([:positive])}")

    start_supervised!(
      {Polianka.EventStore, path: Path.join(dir, "core.db"), name: name, backups_dir: Path.join(dir, "b")},
      id: name
    )

    name
  end

  @doc """
  Start a supervised runner on `store`. Returns `%{runner: pid, fake: agent, opts: opts}`. Defaults: `Fake`,
  owner `"node:t1"`, kinds `session_settings` and `message`, a 100 ms poll (hints are optional: the test app may not run PubSub), no periodic sweep, retry after 20 ms. Pass
  `fake:` to reuse an agent (restart tests) and `id:` to start a second runner.
  """
  def start_runner(store, opts \\ []) do
    fake = opts[:fake] || new_fake()
    id = opts[:id] || make_ref()

    opts =
      Keyword.merge(
        [
          store: store,
          reconciler: Fake,
          state: fake,
          owner: "node:t1",
          kinds: ["session_settings", "message"],
          pull_ms: 100,
          sweep_ms: :infinity,
          sweep_on_start: false,
          retry_ms: 20,
          pending_ms: 50
        ],
        Keyword.drop(opts, [:fake, :id])
      )

    runner = start_supervised!(Supervisor.child_spec({Runner, opts}, id: id))
    %{runner: runner, fake: fake, opts: opts}
  end

  @doc "A new fake world agent (not linked to the test, so it outlives runner restarts)."
  def new_fake do
    {:ok, agent} = Agent.start(fn -> %{world: %{}, crash: %{}, delay: %{}, in_flight: %{}, overlaps: [], calls: []} end)
    on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)
    agent
  end

  @doc "Make the next `n` fetches of `key` raise."
  def crash(fake, key, n), do: Agent.update(fake, &put_in(&1.crash[key], n))

  @doc "Make every fetch of `key` sleep `ms`."
  def slow(fake, key, ms), do: Agent.update(fake, &put_in(&1.delay[key], ms))

  @doc "The fake world map."
  def world(fake), do: Agent.get(fake, & &1.world)

  @doc "Reconcile calls for `key`, oldest first: wanted versions or request states."
  def calls(fake, key), do: Agent.get(fake, fn st -> for {^key, w} <- Enum.reverse(st.calls), do: w end)

  @doc "Keys that were ever fetched twice at once (rule 5 says: none)."
  def overlaps(fake), do: Agent.get(fake, & &1.overlaps)

  @doc "A `hint_filter` that drops the first `n` hints (`:all` drops every hint)."
  def drop_hints(:all), do: fn _seq -> false end

  def drop_hints(n) when is_integer(n) do
    c = :counters.new(1, [])

    fn _seq ->
      :counters.add(c, 1, 1)
      :counters.get(c, 1) > n
    end
  end

  @doc "Wait until seen of `{kind, id}` has `seen_version >= version` and is not pending; returns it."
  def await_seen(store, kind, id, version, timeout \\ 10_000) do
    await(timeout, "seen #{kind}:#{id} v#{version}", fn ->
      case Store.get(store, kind, id, "seen") do
        %{seen_version: sv, state: st} = r when sv >= version and st != "pending" -> r
        _ -> nil
      end
    end)
  end

  @doc "Wait until the request `{kind, id}` is in `state` (or one of a list); returns it."
  def await_request_state(store, kind, id, state, timeout \\ 10_000) do
    states = List.wrap(state)

    await(timeout, "request #{kind}:#{id} in #{inspect(states)}", fn ->
      case Store.get(store, kind, id, "request") do
        %{state: st} = r -> if st in states, do: r
        nil -> nil
      end
    end)
  end

  defp await(timeout, what, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline, what)
  end

  defp poll(fun, deadline, what) do
    case fun.() do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline, do: flunk("timed out waiting for #{what}")
        Process.sleep(5)
        poll(fun, deadline, what)

      r ->
        r
    end
  end
end
