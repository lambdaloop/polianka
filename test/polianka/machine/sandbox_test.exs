defmodule Polianka.Machine.SandboxTest do
  @moduledoc """
  Sandbox reconciler (records lane A, issues 8 and 10): kit + issue regression (SingleDaemon, StartOnlyLeased,
  CrashLoopBounded, QuarantineCleared, NoKillMidTool) and the shadow flip / rollback.
  """
  use ExUnit.Case, async: false

  import Polianka.Records.ReconcilerKit

  alias Polianka.Machine.{FakeSteps, Sandbox}
  alias Polianka.Records.{Runner, Shadow, Store, Switch}

  @owner "machine:h1"
  @t "t1"

  setup do
    store = start_store(:event_store)
    fake = FakeSteps.new(%{current: "v1", running: "v1"})
    on_exit(fn -> if Process.alive?(fake), do: Agent.stop(fake) end)
    Shadow.reset("sandbox", @t)
    st = %{store: store, host: "h1", owner: @owner, steps: FakeSteps, fake: fake, expect_ms: 150}
    %{store: store, fake: fake, st: st}
  end

  defp runner(c, extra \\ %{}),
    do: start_runner(c.store, reconciler: Sandbox, state: Map.merge(c.st, extra), owner: @owner, kinds: ["sandbox"])

  defp mode(c, m), do: {:ok, _} = Switch.set(c.store, "lili", "sandbox", @t, m)

  defp want(c, state) do
    {:ok, r} = Store.want(c.store, "hub", "sandbox", @t, owner: @owner, topic: @t, data: %{"state" => state})
    r
  end

  defp seen(c), do: Store.get(c.store, "sandbox", @t, "seen")

  test "StartOnlyLeased: running is wanted but nothing starts until a TUI holds the lease", c do
    mode(c, "new")
    %{runner: r} = runner(c)
    w = want(c, "running")
    wait_until(fn -> match?(%{reason: "running wanted, waiting for a TUI lease"}, seen(c)) end)
    assert FakeSteps.calls(c.fake, :start) == []

    FakeSteps.node(c.fake, @t, lease: true)
    sweep(r)
    assert await_seen(c.store, "sandbox", @t, w.version).reason == "started"
    assert FakeSteps.calls(c.fake, :start) == [@t]
  end

  test "SingleDaemon: an expectation stored before the start stops a second start while one is in flight", c do
    mode(c, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    FakeSteps.put(c.fake, :start_delay, 200)
    %{runner: r} = runner(c)
    w = want(c, "running")
    wait_until(fn -> match?(%{reason: "starting", data: %{"expect" => _}}, seen(c)) end)
    sweep(r)
    await_seen(c.store, "sandbox", @t, w.version)
    sweep(r)
    Process.sleep(150)

    assert FakeSteps.calls(c.fake, :start) == [@t]
    assert FakeSteps.get(c.fake, :max_in_flight) == 1
    assert seen(c).reason == "running"
  end

  test "CrashLoopBounded: two failed starts quarantine the sandbox with the exit code, no third start", c do
    mode(c, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    FakeSteps.put(c.fake, :start, %{@t => [{:error, 7, "node did not come up"}, {:error, 7, "node did not come up"}]})
    %{runner: r} = runner(c)
    w = want(c, "running")

    s = await_seen(c.store, "sandbox", @t, w.version)
    assert s.state == "error"
    assert s.reason == "quarantined after 2 failed starts: start failed (exit 7): node did not come up"
    assert s.data["quarantined"] == true
    sweep(r)
    Process.sleep(200)
    assert FakeSteps.calls(c.fake, :start) == [@t, @t]
  end

  test "a node that dies right after a good start counts as a failed start", c do
    mode(c, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    %{runner: r} = runner(c)
    w = want(c, "running")
    await_seen(c.store, "sandbox", @t, w.version)

    for _ <- 1..2 do
      FakeSteps.node(c.fake, @t, up: false)
      sweep(r)
      wait_until(fn -> FakeSteps.get(c.fake, :nodes)[@t].up or seen(c).state == "error" end)
    end

    FakeSteps.node(c.fake, @t, up: false)
    sweep(r)
    wait_until(fn -> seen(c).state == "error" end)
    assert seen(c).reason =~ "quarantined after 2 failed starts: node exited after start"
    assert length(FakeSteps.calls(c.fake, :start)) == 2
  end

  test "QuarantineCleared: a new release resets the count and the sandbox starts again", c do
    mode(c, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    FakeSteps.put(c.fake, :start, %{@t => [{:error, 7, "boom"}, {:error, 7, "boom"}]})
    %{runner: r} = runner(c)
    w = want(c, "running")
    assert await_seen(c.store, "sandbox", @t, w.version).data["quarantined"]

    # Committed but not yet followed: still quarantined (counts belong to the running release).
    FakeSteps.put(c.fake, :current, "v2")
    sweep(r)
    Process.sleep(100)
    assert seen(c).data["quarantined"]
    assert length(FakeSteps.calls(c.fake, :start)) == 2

    FakeSteps.put(c.fake, :running, "v2")
    sweep(r)
    wait_until(fn -> match?(%{state: "ok", reason: "started"}, seen(c)) end)
    assert seen(c).data["release"] == "v2"
    assert seen(c).data["fail_starts"] == 0
    assert length(FakeSteps.calls(c.fake, :start)) == 3
  end

  test "NoKillMidTool: stop waits while a session is busy", c do
    mode(c, "new")
    FakeSteps.node(c.fake, @t, up: true, busy: true, lease: true)
    %{runner: r} = runner(c)
    w = want(c, "stopped")
    wait_until(fn -> match?(%{state: "pending"}, seen(c)) end)
    assert FakeSteps.calls(c.fake, :stop) == []

    FakeSteps.node(c.fake, @t, busy: false)
    sweep(r)
    s = await_seen(c.store, "sandbox", @t, w.version)
    assert s.state == "stopped"
    assert FakeSteps.calls(c.fake, :stop) == [@t]
  end

  test "old mode does nothing", c do
    FakeSteps.node(c.fake, @t, lease: true)
    runner(c)
    want(c, "running")
    Process.sleep(300)
    assert FakeSteps.calls(c.fake) == []
    assert seen(c) == nil
  end

  test "shadow compares, flip to new acts, rollback to old leaves the node alone", c do
    mode(c, "shadow")
    FakeSteps.node(c.fake, @t, lease: true)
    %{runner: r} = runner(c)
    want(c, "running")
    wait_until(fn -> Shadow.report("sandbox", @t).differ > 0 end)
    assert FakeSteps.calls(c.fake) == []

    mode(c, "new")
    sweep(r)
    wait_until(fn -> match?(%{state: "ok"}, seen(c)) end)
    assert FakeSteps.calls(c.fake, :start) == [@t]

    mode(c, "old")
    want(c, "stopped")
    Process.sleep(300)
    assert FakeSteps.calls(c.fake, :stop) == []
  end

  test "a stale item (seen moved under the pass) never starts", c do
    mode(c, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    w = want(c, "running")
    stale = Store.pair(c.store, "sandbox", @t)

    {:ok, _} =
      Store.see(c.store, @owner, "sandbox", @t,
        seen_version: 0,
        state: "pending",
        reason: "starting",
        data: %{"expect" => 1}
      )

    assert Sandbox.reconcile(stale, Sandbox.fetch({"sandbox", @t}, c.st), c.st) == :unchanged
    assert FakeSteps.calls(c.fake, :start) == []
    assert w.version == 1
  end

  test "no stored expectation, no start", c do
    mode(c, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    want(c, "running")
    # a writer that may not write this seen: the expectation write fails
    st = %{c.st | owner: "machine:other"}
    item = Store.pair(c.store, "sandbox", @t)

    assert {:pending, "not started, expectation not stored" <> _, _} =
             Sandbox.reconcile(item, Sandbox.fetch({"sandbox", @t}, st), st)

    assert FakeSteps.calls(c.fake, :start) == []
  end

  test "a failed read keeps the failure counts", c do
    mode(c, "new")
    want(c, "running")
    data = %{"release" => "v1", "fail_starts" => 1, "last_failure" => "start failed (exit 7): x"}
    {:ok, _} = Store.see(c.store, @owner, "sandbox", @t, seen_version: 1, state: "pending", reason: "retry", data: data)
    FakeSteps.put(c.fake, :faults, [{:read, :before}])
    item = Store.pair(c.store, "sandbox", @t)

    assert {:pending, "cannot read the node" <> _, ^data} =
             Sandbox.reconcile(item, Sandbox.fetch({"sandbox", @t}, c.st), c.st)
  end

  test "rollback hands an open start back to the old path through the real switch", c do
    mode(c, "new")
    %{runner: r} = runner(c)
    w = want(c, "running")
    wait_until(fn -> match?(%{reason: "running wanted, waiting for a TUI lease"}, seen(c)) end)

    mode(c, "old")
    sweep(r)
    wait_until(fn -> match?(%{reason: "handed back to the old path"}, seen(c)) end)
    FakeSteps.node(c.fake, @t, lease: true)
    sweep(r)
    Process.sleep(200)
    assert FakeSteps.calls(c.fake, :start) == []
    assert seen(c).reason == "handed back to the old path"

    # the old path (bin/polianka-node ensure) brings the node up, then new takes over without a second start
    FakeSteps.node(c.fake, @t, up: true)
    mode(c, "new")
    sweep(r)
    assert await_seen(c.store, "sandbox", @t, w.version).reason == "running"
    assert FakeSteps.calls(c.fake, :start) == []
  end

  test "backfill records a node already running at agent start", c do
    FakeSteps.node(c.fake, @t, up: true)
    Polianka.Machine.Backfill.run(c.st)
    assert %{state: "ok", reason: "backfill: node running"} = seen(c)
    assert Store.get(c.store, "sandbox", @t, "wanted").data["state"] == "running"
  end

  # A sweep of a key whose pass is still running is dropped by the runner: let passes finish first.
  defp sweep(r) do
    wait_until(fn -> Runner.info(r).running == [] end)
    Runner.sweep(r)
  end

  defp wait_until(fun, n \\ 400) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, n - 1)
    end
  end
end
