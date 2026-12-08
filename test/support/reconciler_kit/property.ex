defmodule Polianka.Records.ReconcilerKit.Property do
  @moduledoc """
  The shared reconciler property (spec c13 "Reconciler test kit", c14 section 3 item 2). `check_reconciler/2` runs one
  reconciler, wrapped in `Faulty`, under a generated schedule of writes and faults on a real event store, then waits
  until every touched key settles and checks what every reconciler must keep:

    * crash at each point of a pass: before the act (`:crash_fetch`), after the act but before the record is written
      (`:crash_act`), after the write (`:crash_finish`), and the whole runner killed while an action is in flight;
    * every hint dropped (half the runs), repeated pulls (`:pull` steps, plus three pulls and a sweep at the end that
      must change nothing), stale reads (`:stale_fetch` gives the previous world read, `:stale_item` the previous
      store view of the key);
    * ending (wanted) or cancelling (request) while an action is held before or after the act.

  Every key must settle (wanted: seen at the wanted version, not pending, error or quarantined, `"gone"` when
  ending; request: a final state), no key may run twice at once, and the adapter's `check` holds (its world shows
  each effect at most once, and matches the last wanted version).

  An adapter is a map:

    * `:reconciler`, `:kinds` (the first is the one written), `:owner`, optional `:runner_opts`;
    * `:setup` `fn store -> state end`: the reconciler state (its fake world);
    * `:write` `fn ctx, slot, n -> {kind, id} end`: write a new wanted version of slot `slot` or a new request
      (`n` is unique per run; after a slot was ended mid-action, later writes get `slot + 100` so they hit a fresh id);
    * optional `:end` `fn ctx, {kind, id} -> any end` (default: `Store.finish/5` or `Requests.cancel/4` as
      `:writer`), `:writer` (default `"lili"`), `:settled?` `fn ctx, key -> boolean end` (default above),
      `:check` `fn ctx -> any end` (assertions on the world), `:effects` `fn ctx -> term end` (a snapshot that the
      final repeated pulls must not change), `:slots` (default 3), `:faults` (default all), `:kill_mid` (default
      true; false only to check the rest of a reconciler with a known gap there), `:teardown` `fn state -> any end`
      (stop what `:setup` started).
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1, stop_supervised: 1]
  import StreamData

  alias Polianka.Records.{Kinds, ReconcilerKit, Record, Requests, Runner, Store}

  @faults ~w(crash_fetch crash_act crash_finish stale_fetch stale_item)a
  @settle_ms 15_000

  defmodule Ctl do
    @moduledoc "Fault control for one kit run: armed faults, holds, last reads, overlap log."
    def start do
      {:ok, a} =
        Agent.start(fn ->
          %{
            armed: [],
            keyed: %{},
            actual: %{},
            item: %{},
            in_flight: %{},
            overlaps: [],
            held: %{},
            hits: [],
            runner_id: nil
          }
        end)

      a
    end

    def arm(c, fault), do: Agent.update(c, &%{&1 | armed: &1.armed ++ [fault]})
    def arm(c, key, fault), do: Agent.update(c, &put_in(&1.keyed[key], fault))
    def disarm(c), do: Agent.update(c, &%{&1 | armed: [], keyed: %{}})
    def disarm(c, key), do: Agent.update(c, &%{&1 | keyed: Map.delete(&1.keyed, key)})

    # one pass of `key` starts in `pid`: take its fault (a keyed one first), note overlaps with live passes
    def enter(c, key, pid) do
      Agent.get_and_update(c, fn st ->
        live = st.in_flight |> Map.get(key, []) |> Enum.filter(&Process.alive?/1)
        overlaps = if live != [], do: [key | st.overlaps], else: st.overlaps
        st = %{st | in_flight: Map.put(st.in_flight, key, [pid | live]), overlaps: overlaps}

        case {Map.pop(st.keyed, key), st.armed} do
          {{nil, _}, []} -> {nil, st}
          {{nil, _}, [f | rest]} -> {f, %{st | armed: rest, hits: [{key, f} | st.hits]}}
          {{f, keyed}, _} -> {f, %{st | keyed: keyed, hits: [{key, f} | st.hits]}}
        end
      end)
    end

    def leave(c, key, pid), do: Agent.update(c, &update_in(&1.in_flight[key], fn l -> List.delete(l || [], pid) end))

    def swap(c, field, key, v),
      do: Agent.get_and_update(c, &{Map.get(Map.fetch!(&1, field), key, :none), put_in(&1[field][key], v)})

    def held(c, key, pid), do: Agent.update(c, &put_in(&1.held[key], pid))
    def held_pid(c, key), do: Agent.get(c, &Map.get(&1.held, key))
    def release_all(c), do: Agent.get_and_update(c, &{Map.values(&1.held), %{&1 | held: %{}}})
    def get(c, field), do: Agent.get(c, &Map.fetch!(&1, field))
  end

  defmodule Faulty do
    @moduledoc "Wraps a reconciler (state `%{mod, inner, ctl}`) and injects the fault armed for each pass."
    use Polianka.Records.Reconciler

    alias Polianka.Records.ReconcilerKit.Property.Ctl

    @impl true
    def fetch(key, %{mod: mod, inner: inner, ctl: c}) do
      fault = Ctl.enter(c, key, self())
      Process.put(:kit_pass, %{mod: mod, ctl: c, key: key, fault: fault, inner: inner})
      if fault == :crash_fetch, do: raise("kit: crash before the act of #{inspect(key)}")
      actual = mod.fetch(key, inner)
      prev = Ctl.swap(c, :actual, key, actual)
      if fault == :stale_fetch and prev != :none, do: prev, else: actual
    end

    @impl true
    def reconcile(item, actual, _state) do
      %{mod: mod, ctl: c, key: key, fault: fault, inner: inner} = p = Process.get(:kit_pass)
      prev = Ctl.swap(c, :item, key, item)
      item = if fault == :stale_item and prev != :none, do: prev, else: item
      Process.put(:kit_pass, Map.put(p, :item, item))
      if fault == :hold_before, do: hold(c, key)
      result = mod.reconcile(item, actual, inner)
      if fault in [:hold_after, :kill_mid], do: hold(c, key)
      if fault == :crash_act, do: raise("kit: crash after the act of #{inspect(key)}, before its record")
      result
    end

    @impl true
    def finish(_item, result, ctx) do
      %{mod: mod, ctl: c, key: key, fault: fault, item: item} = Process.get(:kit_pass)
      res = mod.finish(item, result, ctx)
      Ctl.leave(c, key, self())
      if fault == :crash_finish, do: raise("kit: crash after the record of #{inspect(key)}")
      res
    end

    defp hold(c, key) do
      Ctl.held(c, key, self())

      receive do
        :kit_go -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  @doc "StreamData of one run: `{hints, steps}`."
  def run_gen(adapter) do
    slots = Map.get(adapter, :slots, 3)
    faults = Map.get(adapter, :faults, @faults)
    slot = integer(0..(slots - 1))

    kill = if Map.get(adapter, :kill_mid, true), do: [{1, tuple({constant(:kill_mid), slot})}], else: []

    step =
      frequency(
        [
          {4, tuple({constant(:write), slot})},
          {3, tuple({constant(:fault), member_of(faults)})},
          {2, tuple({constant(:end_mid), slot, member_of([:hold_before, :hold_after])})},
          {1, constant(:pull)},
          {1, constant(:restart)}
        ] ++ kill
      )

    tuple({member_of([:hints, :no_hints]), list_of(step, min_length: 1, max_length: 10)})
  end

  @doc "Run the property for `adapter` (`max_runs` default 25)."
  defmacro check_reconciler(adapter, opts \\ []) do
    quote do
      adapter = unquote(adapter)
      opts = unquote(opts)

      ExUnitProperties.check all(
                               run <- unquote(__MODULE__).run_gen(adapter),
                               max_runs: Keyword.get(opts, :max_runs, 25),
                               max_shrinking_steps: Keyword.get(opts, :max_shrinking_steps, 30)
                             ) do
        unquote(__MODULE__).run(adapter, run)
      end
    end
  end

  @doc "One run: a fresh store, runner and fault control; the schedule; then settle and check."
  def run(adapter, {hints, steps}) do
    store = ReconcilerKit.start_store(:event_store)
    c = Ctl.start()
    state = adapter.setup.(store)
    ctx = %{store: store, state: state, ctl: c, adapter: adapter, keys: MapSet.new(), n: 0, hints: hints, gen: %{}}
    ctx = start(ctx)

    try do
      ctx = Enum.reduce(steps, ctx, &step(&2, &1))
      settle(ctx)
      check(ctx)
    after
      _ = stop_supervised(Ctl.get(c, :runner_id))
      # adapter processes may read the store, so they stop before it
      if td = Map.get(adapter, :teardown), do: td.(state)
      _ = stop_supervised(store)
      Agent.stop(c)
    end
  end

  defp start(ctx) do
    a = ctx.adapter
    id = {:kit_runner, System.unique_integer([:positive])}
    hints = if ctx.hints == :no_hints, do: [hint_filter: ReconcilerKit.drop_hints(:all)], else: []

    opts =
      [
        store: ctx.store,
        reconciler: Faulty,
        state: %{mod: a.reconciler, inner: ctx.state, ctl: ctx.ctl},
        owner: a.owner,
        kinds: a.kinds,
        pull_ms: 30,
        sweep_ms: 400,
        sweep_on_start: true,
        retry_ms: 20,
        pending_ms: 30,
        max_crashes: 1_000,
        run_timeout_ms: 10_000
      ] ++ hints ++ Map.get(a, :runner_opts, [])

    runner = start_supervised!(Supervisor.child_spec({Runner, opts}, id: id))
    Agent.update(ctx.ctl, &Map.put(&1, :runner_id, id))
    Map.merge(ctx, %{runner: runner, runner_id: id})
  end

  defp step(ctx, {:write, slot}), do: write(ctx, slot)
  defp step(ctx, {:fault, f}), do: tap(ctx, &Ctl.arm(&1.ctl, f))
  defp step(ctx, :pull), do: tap(ctx, &Runner.pull(&1.runner))

  # a restart is graceful: passes in flight finish first (`:kill_mid` is the abrupt one)
  defp step(ctx, :restart) do
    release(ctx)
    Polianka.TestWait.until(fn -> Runner.info(ctx.runner).running == [] end, 3_000, 5)
    :ok = stop_supervised(ctx.runner_id)
    start(ctx)
  end

  # write, hold the pass of that key before or after its act, end or cancel it meanwhile, then let it go on
  defp step(ctx, {:end_mid, slot, hold}) do
    {ctx, key} = write_key(ctx, slot, hold)

    if held?(ctx, key) do
      end_key(ctx, key)
      release(ctx)
      # an ended wanted record takes no new versions: later writes to this slot go to a fresh one
      %{ctx | gen: Map.update(ctx.gen, slot, 1, &(&1 + 1))}
    else
      Ctl.disarm(ctx.ctl, key)
      ctx
    end
  end

  # write, hold the pass after its act, kill the runner meanwhile, start a new one
  defp step(ctx, {:kill_mid, slot}) do
    {ctx, key} = write_key(ctx, slot, :kill_mid)
    _ = held?(ctx, key)
    Ctl.disarm(ctx.ctl, key)
    :ok = stop_supervised(ctx.runner_id)
    _ = Ctl.release_all(ctx.ctl)
    start(ctx)
  end

  defp write(ctx, slot), do: ctx |> write_key(slot, nil) |> elem(0)

  defp write_key(ctx, slot, hold) do
    n = ctx.n + 1
    ctx = %{ctx | n: n}
    key = ctx.adapter.write.(ctx, slot + 100 * Map.get(ctx.gen, slot, 0), n)
    if hold, do: Ctl.arm(ctx.ctl, key, hold)
    {%{ctx | keys: MapSet.put(ctx.keys, key)}, key}
  end

  defp held?(ctx, key) do
    deadline = System.monotonic_time(:millisecond) + 3_000

    Stream.repeatedly(fn -> Ctl.held_pid(ctx.ctl, key) end)
    |> Enum.find_value(fn pid ->
      cond do
        pid != nil -> true
        System.monotonic_time(:millisecond) > deadline -> false
        true -> Process.sleep(5) && nil
      end
    end)
  end

  defp release(ctx), do: for(pid <- Ctl.release_all(ctx.ctl), do: send(pid, :kit_go))

  defp end_key(ctx, {kind, id} = key) do
    writer = Map.get(ctx.adapter, :writer, "lili")

    case ctx.adapter[:end] do
      nil ->
        res =
          if request?(kind),
            do: Requests.cancel(ctx.store, writer, kind, id, "kit: cancelled mid-action"),
            else: Store.finish(ctx.store, writer, kind, id, "kit: ended mid-action")

        assert match?({:ok, _}, res), "kit could not end #{inspect(key)} as #{writer}: #{inspect(res)}"

      f ->
        f.(ctx, key)
    end
  end

  defp request?(kind), do: match?(%{shape: :request}, Kinds.get(kind))

  # Keys settle with the armed faults still armed (a pass consumes them); then the faults are cleared and the keys
  # must still be settled once the runner is idle.
  defp settle(ctx) do
    Agent.update(ctx.ctl, &%{&1 | keyed: %{}})
    release(ctx)
    settle_keys(ctx)
    Ctl.disarm(ctx.ctl)
    idle(ctx)
    settle_keys(ctx)
  end

  defp settle_keys(ctx) do
    settled? = Map.get(ctx.adapter, :settled?, &settled?/2)
    deadline = System.monotonic_time(:millisecond) + @settle_ms

    # every record of the kinds, also the ones a reconciler wrote itself (an adhoc decision request)
    keys = MapSet.union(ctx.keys, MapSet.new(Store.list(ctx.store, kinds: ctx.adapter.kinds), &{&1.kind, &1.id}))

    Enum.each(keys, fn key ->
      wait(fn -> settled?.(ctx, key) end, deadline, fn ->
        "#{inspect(key)} did not settle: #{inspect(view(ctx.store, key))}\nfaults hit: " <>
          inspect(Enum.reverse(Ctl.get(ctx.ctl, :hits)))
      end)
    end)
  end

  @doc "Default settle: a wanted key's seen is at the wanted version and not pending/error; a request is final."
  def settled?(ctx, {kind, id} = key) do
    if request?(kind) do
      match?(%Record{}, r = view(ctx.store, key)) and Record.final?(r)
    else
      case Store.pair(ctx.store, kind, id) do
        %{wanted: nil} ->
          true

        %{wanted: w, seen: %Record{seen_version: v, state: st}} when v == w.version ->
          if Record.ending?(w), do: st == "gone", else: st not in ~w(pending error quarantined)

        _ ->
          false
      end
    end
  end

  def view(store, {kind, id}) do
    if request?(kind), do: Store.get(store, kind, id, "request"), else: Store.pair(store, kind, id)
  end

  defp idle(ctx) do
    deadline = System.monotonic_time(:millisecond) + @settle_ms

    wait(
      fn ->
        i = Runner.info(ctx.runner)
        i.running == [] and i.changed == [] and i.swept == []
      end,
      deadline,
      fn -> "runner not idle: #{inspect(Runner.info(ctx.runner))}" end
    )
  end

  defp check(ctx) do
    assert Ctl.get(ctx.ctl, :overlaps) == [], "a key ran twice at once: #{inspect(Ctl.get(ctx.ctl, :overlaps))}"
    if f = ctx.adapter[:check], do: f.(ctx)

    # repeated pulls and a sweep on a settled store change no state and no effect (rule 4); a second round writes
    # nothing at all (the first may still reword a reason, e.g. "applied" -> "matches")
    before = snapshot(ctx, :states)
    repull(ctx)
    after_ = snapshot(ctx, :states)
    assert after_ == before, "repeated pulls changed a settled store or world: #{diff(before, after_)}"
    before = snapshot(ctx, :full)
    repull(ctx)
    after_ = snapshot(ctx, :full)
    assert after_ == before, "repeated pulls keep rewriting settled records: #{diff(before, after_)}"
  end

  defp diff({recs, fx}, {recs2, fx2}),
    do: inspect(%{gone: recs -- recs2, new: recs2 -- recs, effects: if(fx == fx2, do: :same, else: {fx, fx2})})

  defp repull(ctx) do
    for _ <- 1..3, do: :ok = Runner.pull(ctx.runner)
    :ok = Runner.sweep(ctx.runner)
    idle(ctx)
  end

  defp snapshot(ctx, how) do
    recs =
      for r <- Store.list(ctx.store, kinds: ctx.adapter.kinds) do
        if how == :full,
          do: {r.kind, r.id, r.half, r.state, r.version, r.seen_version, r.reason, r.data},
          else: {r.kind, r.id, r.half, r.state, r.seen_version}
      end

    effects = if f = ctx.adapter[:effects], do: f.(ctx)
    {Enum.sort(recs), effects}
  end

  defp wait(fun, deadline, msg) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk(msg.())
      true -> Process.sleep(10) && wait(fun, deadline, msg)
    end
  end
end
