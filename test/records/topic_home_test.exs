defmodule Polianka.Records.TopicHomeTest do
  @moduledoc "Lane H: one home per topic (`topic_home`) and the hub's move step machine (`topic_move`)."
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Config
  alias Polianka.Migrate.Flip
  alias Polianka.Records.{Record, Runner, Shadow, Store, Switch}
  alias Polianka.TopicLink.{HomeRec, MoveRec}

  # the runner finds keys/1 with function_exported?, which is false while the module is not loaded yet
  setup_all do
    Enum.each([HomeRec, MoveRec], &Code.ensure_loaded!/1)
    :ok
  end

  @topic "t1"
  @node "node:t1"

  defmodule World do
    @moduledoc "A fake machine (`HomeWorld` with an agent first): daemons, a block flag, whether `stop` stops."

    def new(daemons, opts \\ []) do
      {:ok, a} =
        Agent.start(fn -> %{daemons: daemons, blocked: false, stops: 0, sticky: opts[:sticky] == true} end)

      a
    end

    def facts(a, _topic), do: %{daemons: get(a).daemons, starting: 0, child: false}

    def stop(a, _topic),
      do: Agent.update(a, &%{&1 | stops: &1.stops + 1, daemons: if(&1.sticky, do: &1.daemons, else: 0)})

    def block(a, _topic), do: Agent.update(a, &%{&1 | blocked: true})
    def allow(a, _topic), do: Agent.update(a, &%{&1 | blocked: false})

    def get(a), do: Agent.get(a, & &1)
    def unstick(a), do: Agent.update(a, &%{&1 | sticky: false, daemons: 0})
  end

  setup do
    {:ok, store: start_store(:event_store)}
  end

  defp switch(s, mode) do
    {:ok, _} = Switch.set(s, "lili", "topic_home", @topic, mode)
    {:ok, _} = Switch.set(s, "lili", "topic_move", @topic, mode)
  end

  defp home(s, host),
    do: {:ok, _} = Store.want(s, "lili", "topic_home", @topic, topic: @topic, owner: @node, data: %{"home" => host})

  defp node_runner(s, host, world) do
    start_runner(s,
      id: {:node, host},
      reconciler: HomeRec,
      owner: @node,
      kinds: ["topic_home"],
      state: %{host: host, world: {World, world}, store: s},
      sweep_ms: 30,
      sweep_on_start: true,
      reader: "#{@node}/#{host}"
    )
  end

  defp hub_runner(s),
    do:
      start_runner(s,
        id: :hub,
        reconciler: MoveRec,
        owner: "hub",
        kinds: ["topic_move"],
        state: %{store: s},
        sweep_ms: 30
      )

  defp seen(s), do: Store.get(s, "topic_home", @topic, "seen")
  defp wanted(s), do: Store.get(s, "topic_home", @topic, "wanted")

  defp eventually(fun, n \\ 200) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && eventually(fun, n - 1)
    end
  end

  # monitor: the stored gate never lets two machines start the topic at once (OneHome)
  defp watch(s, hosts) do
    parent = self()

    spawn_link(fn ->
      loop = fn loop, bad ->
        receive do
          {:stop, from} -> send(from, {:watched, bad})
        after
          2 ->
            n = Enum.count(hosts, &HomeRec.may_start?(@topic, store: s, host: &1))
            loop.(loop, if(n > 1, do: bad + 1, else: bad))
        end
      end

      loop.(loop, 0)
      send(parent, :never)
    end)
  end

  defp watched(pid) do
    send(pid, {:stop, self()})
    assert_receive {:watched, bad}, 2_000
    bad
  end

  describe "decide/3" do
    defp pair(data, seen \\ nil, opts \\ []) do
      w = %Record{kind: "topic_home", id: @topic, half: "wanted", version: 2, state: opts[:state], data: data}
      %{wanted: w, seen: seen}
    end

    defp s_at(state, host, v \\ 2), do: %Record{half: "seen", seen_version: v, state: state, data: %{"home" => host}}
    defp f(n), do: %{daemons: n, starting: 0, child: false}

    test "the first home starts at once" do
      assert {:allow, {:seen, "running", _, %{"home" => "a"}}} = HomeRec.decide(pair(%{"home" => "a"}), f(0), "a")
      assert {:allow, :skip} = HomeRec.decide(pair(%{"home" => "a"}, s_at("running", "a")), f(1), "a")
    end

    test "the new home waits for the old one to release this version" do
      p = pair(%{"home" => "b", "from" => "a"})
      assert {:block, {:wait, _}} = HomeRec.decide(p, f(0), "b")
      assert {:block, {:wait, _}} = HomeRec.decide(pair(p.wanted.data, s_at("released", "a", 1)), f(0), "b")
      assert {:allow, {:seen, "running", _, _}} = HomeRec.decide(pair(p.wanted.data, s_at("released", "a")), f(0), "b")
    end

    test "the old home stops once, then releases" do
      d = %{"home" => "b", "from" => "a"}
      assert {:stop, {:pending, _, %{"stopping" => 2}}} = HomeRec.decide(pair(d), f(2), "a")
      stopping = %Record{half: "seen", seen_version: 1, state: "pending", data: %{"home" => "a", "stopping" => 2}}
      assert {:block, {:pending, _, _}} = HomeRec.decide(pair(d, stopping), f(2), "a")
      assert {:block, {:seen, "released", _, %{"home" => "a"}}} = HomeRec.decide(pair(d, stopping), f(0), "a")
      assert {:block, :skip} = HomeRec.decide(pair(d, s_at("running", "b")), f(0), "a")
    end

    test "a third machine stops strays and otherwise stays out" do
      assert {:stop, :skip} = HomeRec.decide(pair(%{"home" => "a"}), f(1), "c")
      assert {:block, :skip} = HomeRec.decide(pair(%{"home" => "a"}), f(0), "c")
    end
  end

  test "a move releases on A before B may start, and ends done", %{store: s} do
    switch(s, "new")
    home(s, "a")
    wa = World.new(1)
    wb = World.new(0)
    node_runner(s, "a", wa)
    node_runner(s, "b", wb)
    eventually(fn -> match?(%{state: "running", data: %{"home" => "a"}}, seen(s)) end)
    assert HomeRec.may_start?(@topic, store: s, host: "a")
    refute HomeRec.may_start?(@topic, store: s, host: "b")

    w = watch(s, ["a", "b"])
    hub_runner(s)
    {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
    assert %{state: "done", data: %{"step" => "started", "v" => 2}} = await_request_state(s, "topic_move", id, "done")

    # the finished move drops the old home from the wanted half; b takes the new version up without stopping
    Polianka.TestWait.until(fn -> match?(%{version: 3, data: %{"home" => "b"}}, wanted(s)) end)
    refute Map.get(wanted(s).data, "from")
    Polianka.TestWait.until(fn -> match?(%{state: "running", seen_version: 3, data: %{"home" => "b"}}, seen(s)) end)

    assert watched(w) == 0
    assert World.get(wa).stops == 1 and World.get(wa).blocked
    assert World.get(wb).stops == 0
    refute World.get(wb).blocked
    assert HomeRec.may_start?(@topic, store: s, host: "b")
    refute HomeRec.may_start?(@topic, store: s, host: "a")
    assert HomeRec.home(s, @topic) == "b"
  end

  test "on a topic node the gate reads the topic's own store without a store: option", %{store: s} do
    # a topic node runs no Polianka.EventStore; Topic.Store routes its topic to topic.db
    t = "t_gate_#{System.unique_integer([:positive])}"
    {:ok, _} = Switch.set(s, "lili", "topic_home", t, "new")
    {:ok, _} = Store.want(s, "lili", "topic_home", t, topic: t, owner: "node:" <> t, data: %{"home" => "b"})
    :ok = Polianka.Topic.Store.put_file(t, s)
    on_exit(fn -> Polianka.Topic.Store.put_core(t) end)

    refute HomeRec.may_start?(t, host: "a")
  end

  test "the hub refuses moves it cannot make", %{store: s} do
    home(s, "a")
    hub_runner(s)
    {:ok, %{id: off}} = MoveRec.request_move(s, "lili", @topic, "b")
    assert %{reason: "topic_move and topic_home" <> _} = await_request_state(s, "topic_move", off, "failed")

    switch(s, "new")
    {:ok, _} = Store.want(s, "lili", "topic_home", @topic, merge: %{"x" => 1})
    {:ok, %{id: same}} = MoveRec.request_move(s, "lili", @topic, "a")
    assert %{reason: reason} = await_request_state(s, "topic_move", same, "failed")
    assert reason =~ "already lives"

    {:ok, %{id: late}} = MoveRec.request_move(s, "lili", "t9", "b", deadline_ms: 1)
    assert %{reason: "deadline passed" <> _} = await_request_state(s, "topic_move", late, "failed")
  end

  test "a second open move of the topic is refused", %{store: s} do
    switch(s, "new")
    home(s, "a")
    {:ok, %{id: one}} = MoveRec.request_move(s, "lili", @topic, "b")

    {:ok, %{id: two}} =
      Store.request(s, "hub", "topic_move", "move:t1:x", %{
        owner: "hub",
        topic: @topic,
        data: %{"topic" => @topic, "from" => "a", "to" => "c"}
      })

    {:ok, r1} = Store.advance(s, "hub", "topic_move", one, "accepted", %{reason: "test"})

    assert {:error, "another move" <> _} =
             MoveRec.reconcile(Store.get(s, "topic_move", two, "request"), nil, %{store: s})

    assert {:move, [{:want, "topic_home", @topic, _}], _, %{"v" => 2}} = MoveRec.reconcile(r1, nil, %{store: s})
  end

  test "the want step and the running step land in one write", %{store: s} do
    switch(s, "new")
    home(s, "a")
    {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
    {:ok, r} = Store.advance(s, "hub", "topic_move", id, "accepted", %{reason: "test"})
    result = MoveRec.reconcile(r, nil, %{store: s})
    ctx = %{store: s, writer: "hub", key: {"topic_move", id}}
    assert {:ok, _} = MoveRec.finish(r, result, ctx)
    assert %{version: 2, data: %{"home" => "b", "from" => "a"}} = Store.get(s, "topic_home", @topic, "wanted")
    assert %{state: "running", data: %{"step" => "released", "v" => 2}} = Store.get(s, "topic_move", id, "request")
    # a stale rerun of the same pass writes nothing: the home CAS fails, so the move step does not move either
    assert {:error, _} = MoveRec.finish(r, result, ctx)
    assert %{version: 2} = Store.get(s, "topic_home", @topic, "wanted")
    assert %{state: "running", data: %{"v" => 2}} = Store.get(s, "topic_move", id, "request")
  end

  test "a stored home survives a restart of the node: the old home stays shut", %{store: s} do
    switch(s, "new")
    home(s, "a")
    {:ok, _} = Store.want(s, "hub", "topic_home", @topic, merge: %{"home" => "b", "from" => "a"})
    # the in-memory :moved mark is gone after a restart; the gate reads the record
    refute HomeRec.may_start?(@topic, store: s, host: "a")
    refute HomeRec.may_start?(@topic, store: s, host: "b")
    node_runner(s, "a", World.new(0))
    node_runner(s, "b", World.new(0))
    eventually(fn -> match?(%{state: "running", seen_version: 2, data: %{"home" => "b"}}, seen(s)) end)
    refute HomeRec.may_start?(@topic, store: s, host: "a")
    assert HomeRec.may_start?(@topic, store: s, host: "b")
  end

  test "cancel before the new home started brings the topic back", %{store: s} do
    switch(s, "new")
    home(s, "a")
    wa = World.new(1, sticky: true)
    node_runner(s, "a", wa)
    node_runner(s, "b", World.new(0))
    eventually(fn -> match?(%{state: "running"}, seen(s)) end)
    hub_runner(s)
    {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
    await_request_state(s, "topic_move", id, "running")
    # A cannot stop its session, so B never starts; Lili gives up
    assert {:ok, %{state: "cancelled"}} = MoveRec.cancel_move(s, "lili", id)
    assert %{version: 3, data: %{"home" => "a", "from" => "b"}} = Store.get(s, "topic_home", @topic, "wanted")
    World.unstick(wa)
    eventually(fn -> match?(%{state: "running", seen_version: 3, data: %{"home" => "a"}}, seen(s)) end)
    assert HomeRec.may_start?(@topic, store: s, host: "a")
  end

  # issues regression (lane H, synthetic per Q4): the old path flips the catalog on the new node's hello, so B may
  # start while A still runs its sessions. With records B waits for A's released seen at this version.
  test "regression: B never starts while A still runs", %{store: s} do
    home(s, "a")
    wa = World.new(2, sticky: true)
    # old: the record gate says yes everywhere (today's marks and catalog decide), so while A still runs two
    # sessions the same OneHome monitor that reads zero below counts B as a second starter: the old path fails it
    assert HomeRec.may_start?(@topic, store: s, host: "a") and HomeRec.may_start?(@topic, store: s, host: "b")
    old = watch(s, ["a", "b"])
    Process.sleep(50)
    assert watched(old) > 0
    assert World.get(wa).daemons == 2

    switch(s, "new")
    node_runner(s, "a", wa)
    node_runner(s, "b", World.new(0))
    eventually(fn -> match?(%{state: "running"}, seen(s)) end)
    w = watch(s, ["a", "b"])
    hub_runner(s)
    {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
    await_request_state(s, "topic_move", id, "running")

    # A's sessions do not go down: many passes later B still may not start and the move stays open
    Process.sleep(300)
    refute HomeRec.may_start?(@topic, store: s, host: "b")
    assert %{state: "pending", data: %{"home" => "a", "stopping" => 2}} = seen(s)
    assert World.get(wa).stops == 1
    assert %{state: "running"} = Store.get(s, "topic_move", id, "request")

    World.unstick(wa)
    await_request_state(s, "topic_move", id, "done")
    assert HomeRec.may_start?(@topic, store: s, host: "b")
    assert watched(w) == 0
  end

  test "an ended topic is shut everywhere and seen gone", %{store: s} do
    switch(s, "new")
    home(s, "a")
    wa = World.new(1)
    node_runner(s, "a", wa)
    eventually(fn -> match?(%{state: "running"}, seen(s)) end)
    {:ok, _} = Store.finish(s, "lili", "topic_home", @topic, "topic closed")
    eventually(fn -> match?(%{state: "gone"}, seen(s)) end)
    assert World.get(wa).daemons == 0
    refute HomeRec.may_start?(@topic, store: s, host: "a")
  end

  describe "switch" do
    test "old: nothing is written and the gate is today's", %{store: s} do
      home(s, "a")
      %{runner: r} = node_runner(s, "a", World.new(0))
      :ok = Runner.pull(r)
      Process.sleep(100)
      assert seen(s) == nil
      assert HomeRec.may_start?(@topic, store: s, host: "z")
      assert HomeRec.home(s, @topic) == nil
    end

    test "shadow compares with today's gate and acts on nothing, then flips and rolls back", %{store: s} do
      Shadow.reset("topic_home", @topic)
      {:ok, _} = Switch.set(s, "lili", "topic_home", @topic, "shadow")
      home(s, Flip.host())
      wa = World.new(0)
      node_runner(s, Flip.host(), wa)
      eventually(fn -> Shadow.report("topic_home", @topic).same > 0 end)
      assert Shadow.report("topic_home", @topic).differ == 0
      assert seen(s) == nil and not World.get(wa).blocked

      {:ok, _} = Switch.set(s, "lili", "topic_home", @topic, "new")
      eventually(fn -> match?(%{state: "running"}, seen(s)) end)
      assert HomeRec.home(s, @topic) == Flip.host()

      Config.put_test(:records_rollback, true)
      assert HomeRec.home(s, @topic) == nil
      assert HomeRec.may_start?(@topic, store: s, host: "elsewhere")
    end
  end

  describe "close_topic" do
    test "close stops the home once and refuses starts, the next attach reopens it", %{store: s} do
      switch(s, "new")
      home(s, "a")
      wa = World.new(0)
      node_runner(s, "a", wa)
      eventually(fn -> match?(%{state: "running"}, seen(s)) end)
      Agent.update(wa, &%{&1 | daemons: 2})

      assert :ok = HomeRec.close(s, "hub", @topic)
      refute HomeRec.may_start?(@topic, store: s, host: "a")
      eventually(fn -> match?(%{state: "closed", seen_version: 2}, seen(s)) end)
      assert World.get(wa).stops == 1 and World.get(wa).blocked
      # a second close changes nothing
      assert :ok = HomeRec.close(s, "hub", @topic)
      assert Store.get(s, "topic_home", @topic, "wanted").version == 2

      assert :ok = HomeRec.open(s, "hub", @topic)
      # the attach that reopened may start before the node's next pass
      assert HomeRec.may_start?(@topic, store: s, host: "a")
      refute HomeRec.may_start?(@topic, store: s, host: "b")
      eventually(fn -> match?(%{state: "running", seen_version: 3}, seen(s)) end)
      refute World.get(wa).blocked
    end

    test "close fails an open move and the old home only stops", %{store: s} do
      switch(s, "new")
      home(s, "a")
      wa = World.new(0)
      wb = World.new(0)
      node_runner(s, "a", wa)
      eventually(fn -> match?(%{state: "running"}, seen(s)) end)
      Agent.update(wa, &%{&1 | daemons: 1, sticky: true})
      node_runner(s, "b", wb)
      hub_runner(s)
      {:ok, m} = MoveRec.request_move(s, "lili", @topic, "b")
      eventually(fn -> match?(%{state: "pending"}, seen(s)) end)

      assert :ok = HomeRec.close(s, "hub", @topic)
      await_request_state(s, "topic_move", m.id, "failed")
      World.unstick(wa)
      eventually(fn -> match?(%{state: "closed", data: %{"home" => "b"}}, seen(s)) end)
      refute HomeRec.may_start?(@topic, store: s, host: "a")
      refute HomeRec.may_start?(@topic, store: s, host: "b")
    end

    test "close and open are no-ops in mode old", %{store: s} do
      home(s, "a")
      assert :ok = HomeRec.close(s, "hub", @topic)
      assert Store.get(s, "topic_home", @topic, "wanted").version == 1
      assert HomeRec.may_start?(@topic, store: s, host: "a")
    end
  end
end
