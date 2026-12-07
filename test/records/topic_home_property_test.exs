defmodule Polianka.Records.TopicHomePropertyTest do
  # Lane H gate: a seeded random run of the node runners (HomeRec on hosts a, b, c) and the hub runner
  # (MoveRec), all started by ReconcilerKit, with faults: moves, cancels, runner kills, dropped hints
  # (pull only) and a home whose daemons do not stop. After every step: at most one host may start the
  # topic (OneHome, also watched between steps) and at most one move is accepted or running. At the end:
  # every move is final, seen is running at the last wanted version on the wanted home, and only that
  # host may start the topic (HomeConverges).
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Polianka.Records.{ReconcilerKit, Store, Switch}
  alias Polianka.TopicLink.{HomeRec, MoveRec}

  # the runner finds keys/1 with function_exported?, which is false while the module is not loaded yet
  setup_all do
    Enum.each([HomeRec, MoveRec], &Code.ensure_loaded!/1)
    :ok
  end

  @topic "t1"
  @node "node:t1"
  @hosts ~w(a b c)
  @steps 30
  @names %{
    "a" => :topic_home_prop_a,
    "b" => :topic_home_prop_b,
    "c" => :topic_home_prop_c,
    "hub" => :topic_home_prop_hub
  }

  defmodule World do
    @moduledoc "A fake machine: how many daemons run the topic, and whether `stop` stops them."

    def new(daemons), do: elem(Agent.start(fn -> %{daemons: daemons, sticky: false} end), 1)
    def facts(a, _topic), do: %{daemons: Agent.get(a, & &1.daemons), starting: 0, child: false}
    def stop(a, _topic), do: Agent.update(a, &if(&1.sticky, do: &1, else: %{&1 | daemons: 0}))
    def block(_a, _topic), do: :ok
    def allow(_a, _topic), do: :ok
    def stick(a), do: Agent.update(a, &%{&1 | sticky: true, daemons: max(&1.daemons, 1)})
    def unstick(a), do: Agent.update(a, &%{&1 | sticky: false, daemons: 0})
  end

  for seed <- [1, 2, 3, 4], hints <- [:hints, :no_hints] do
    @tag timeout: 120_000
    test "seed #{seed} #{hints}: never two homes, and the wanted home ends running" do
      run(unquote(seed), unquote(hints))
    end
  end

  defp run(seed, hints) do
    ctx = setup_run(seed, hints)
    :rand.seed(:exsss, {seed, 13, 17})
    w = watch(ctx.store)

    for i <- 1..@steps do
      step = Enum.random(~w(move move move cancel kill_node kill_hub stick unstick wait)a)
      do_step(step, Map.put(ctx, :i, i))
      check(ctx, "step #{i} #{step}")
    end

    do_step(:unstick, ctx)
    converged(ctx)
    assert watched(w) == 0, "seed #{seed}: two hosts could start the topic at once"
  end

  defp setup_run(seed, hints) do
    s = ReconcilerKit.start_store(:event_store)
    for kind <- ~w(topic_home topic_move), do: {:ok, _} = Switch.set(s, "lili", kind, @topic, "new")
    {:ok, _} = Store.want(s, "lili", "topic_home", @topic, topic: @topic, owner: @node, data: %{"home" => "a"})

    filter = if hints == :no_hints, do: [hint_filter: ReconcilerKit.drop_hints(:all)], else: []
    worlds = Map.new(@hosts, &{&1, World.new(if &1 == "a", do: 1, else: 0)})
    ctx = %{store: s, worlds: worlds, seed: seed, filter: filter}
    for h <- @hosts, do: node_runner(ctx, h)
    hub_runner(ctx)
    ctx
  end

  # every move ends, at least one ran to done, and the last wanted home is the one running and the only starter
  defp converged(%{store: s, seed: seed}) do
    moves =
      for %{id: id} <- Store.list(s, kind: "topic_move") do
        r = await_final(s, id)
        assert r.state in ~w(done failed cancelled), "seed #{seed}: move #{id} ended #{inspect(r)}"
        r
      end

    assert Enum.any?(moves, &(&1.state == "done")), "seed #{seed}: no move finished, the run tested nothing"

    wanted = Store.get(s, "topic_home", @topic, "wanted")
    home = wanted.data["home"]
    seen = ReconcilerKit.await_seen(s, "topic_home", @topic, wanted.version)
    assert %{state: "running", data: %{"home" => ^home}} = seen, "seed #{seed}: seen #{inspect(seen)}"
    assert Enum.filter(@hosts, &HomeRec.may_start?(@topic, store: s, host: &1)) == [home]
  end

  defp do_step(:move, ctx) do
    to = Enum.random(@hosts)
    # refusals (same home, another open move) are fine: they end failed
    {:ok, %{id: id}} = MoveRec.request_move(ctx.store, Enum.random(~w(lili hub)), @topic, to)
    # let the hub take it (or refuse it) so later faults hit moves in flight, not only refusals
    wait_for(fn -> Store.get(ctx.store, "topic_move", id, "request").state != "new" end, 50)
  end

  defp do_step(:cancel, ctx) do
    case Store.list(ctx.store, kind: "topic_move", states: ~w(new accepted running)) do
      [] -> :ok
      open -> MoveRec.cancel_move(ctx.store, "lili", Enum.random(open).id)
    end
  end

  defp do_step(:kill_node, ctx), do: kill(name(ctx, Enum.random(@hosts)))
  defp do_step(:kill_hub, ctx), do: kill(name(ctx, "hub"))

  defp do_step(:stick, ctx) do
    home = Store.get(ctx.store, "topic_home", @topic, "wanted").data["home"]
    World.stick(ctx.worlds[home])
  end

  defp do_step(:unstick, ctx), do: Enum.each(ctx.worlds, fn {_, a} -> World.unstick(a) end)
  defp do_step(:wait, _ctx), do: Process.sleep(Enum.random([50, 150, 300]))

  defp check(ctx, what) do
    starters = Enum.filter(@hosts, &HomeRec.may_start?(@topic, store: ctx.store, host: &1))
    assert length(starters) <= 1, "seed #{ctx.seed} #{what}: #{inspect(starters)} may all start"
    live = Store.list(ctx.store, kind: "topic_move", states: ~w(accepted running))
    assert length(live) <= 1, "seed #{ctx.seed} #{what}: two live moves #{inspect(Enum.map(live, & &1.id))}"
  end

  defp node_runner(ctx, host) do
    ReconcilerKit.start_runner(
      ctx.store,
      [
        name: name(ctx, host),
        reconciler: HomeRec,
        owner: @node,
        kinds: ["topic_home"],
        state: %{host: host, world: {World, ctx.worlds[host]}, store: ctx.store},
        sweep_ms: 50,
        sweep_on_start: true,
        reader: "#{@node}/#{host}"
      ] ++ ctx.filter
    )
  end

  defp hub_runner(ctx) do
    ReconcilerKit.start_runner(
      ctx.store,
      [
        name: name(ctx, "hub"),
        reconciler: MoveRec,
        owner: "hub",
        kinds: ["topic_move"],
        state: %{store: ctx.store},
        sweep_ms: 50,
        reader: "hub/prop"
      ] ++ ctx.filter
    )
  end

  # fixed names: the cases run one at a time (async: false) and each test's runners stop with it
  defp name(_ctx, who), do: Map.fetch!(@names, who)

  defp kill(name) do
    pid = Process.whereis(name)
    if pid, do: Process.exit(pid, :kill)
    wait_until(fn -> (p = Process.whereis(name)) != nil and p != pid end)
  end

  defp await_final(s, id, n \\ 400) do
    r = Store.get(s, "topic_move", id, "request")

    cond do
      r.state in ~w(done failed cancelled) -> r
      n == 0 -> r
      true -> Process.sleep(20) && await_final(s, id, n - 1)
    end
  end

  defp wait_until(fun) do
    if wait_for(fun, 100), do: :ok, else: flunk("runner did not restart")
  end

  defp wait_for(fun, n) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> Process.sleep(10) && wait_for(fun, n - 1)
    end
  end

  # OneHome between steps: the stored gate never lets two hosts start the topic at once
  defp watch(s) do
    spawn_link(fn ->
      loop = fn loop, bad ->
        receive do
          {:stop, from} -> send(from, {:watched, bad})
        after
          2 ->
            n = Enum.count(@hosts, &HomeRec.may_start?(@topic, store: s, host: &1))
            loop.(loop, if(n > 1, do: bad + 1, else: bad))
        end
      end

      loop.(loop, 0)
    end)
  end

  defp watched(pid) do
    send(pid, {:stop, self()})
    assert_receive {:watched, bad}, 2_000
    bad
  end
end
