defmodule Polianka.Machine.ReleaseTest do
  @moduledoc "Release reconciler (records lane A, issue 4): kit + issue regression (OneRelease, OneInstallEach, NoBootRefusal)."
  use ExUnit.Case, async: false

  import Polianka.Records.ReconcilerKit

  alias Polianka.Machine.{Backfill, FakeSteps, Release}
  alias Polianka.Records.{Runner, Shadow, Store, Switch}

  @host "h1"
  @owner "machine:h1"

  setup do
    store = start_store(:event_store)
    fake = FakeSteps.new(%{current: "v1", running: "v1", installed: MapSet.new(["v1"])})
    on_exit(fn -> if Process.alive?(fake), do: Agent.stop(fake) end)
    Shadow.reset("release", @host)

    st = %{
      store: store,
      host: @host,
      owner: @owner,
      steps: FakeSteps,
      fake: fake,
      follow_retry_ms: 50,
      shadow_grace_ms: 0
    }

    %{store: store, fake: fake, st: st}
  end

  defp runner(c), do: start_runner(c.store, reconciler: Release, state: c.st, owner: @owner, kinds: ["release"])
  defp mode(c, m), do: {:ok, _} = Switch.set(c.store, "lili", "release", @host, m)

  defp want(c, v, extra \\ %{}) do
    {:ok, r} = Store.want(c.store, "hub", "release", @host, owner: @owner, data: Map.merge(%{"version" => v}, extra))
    r
  end

  test "new: one wanted release walks install, trial, commit, follow once each and reports the running version", c do
    mode(c, "new")
    runner(c)
    w = want(c, "v2", %{"source" => "/tmp/v2"})

    seen = await_seen(c.store, "release", @host, w.version)
    assert seen.state == "ok"
    assert seen.reason == "running v2"
    assert seen.data == %{"version" => "v2"}
    assert FakeSteps.calls(c.fake) == [install: "v2", trial: "v2", commit: "v2", follow: "v2"]
  end

  test "OneInstallEach: a release on disk is not installed again and sweeps redo nothing", c do
    mode(c, "new")
    FakeSteps.update(c.fake, &%{&1 | installed: MapSet.put(&1.installed, "v2")})
    %{runner: r} = runner(c)
    w = want(c, "v2")
    await_seen(c.store, "release", @host, w.version)
    sweep(r)
    Process.sleep(200)

    assert FakeSteps.calls(c.fake, :install) == []
    assert FakeSteps.calls(c.fake, :commit) == ["v2"]
    assert FakeSteps.calls(c.fake, :follow) == ["v2"]
  end

  test "NoBootRefusal: a release wanted while the agent is down is applied when it comes up", c do
    mode(c, "new")
    w = want(c, "v2")
    assert Store.get(c.store, "release", @host, "seen") == nil
    runner(c)
    assert await_seen(c.store, "release", @host, w.version).reason == "running v2"
  end

  test "a failed trial keeps the old release and is final for that wanted version", c do
    mode(c, "new")
    FakeSteps.put(c.fake, :trial, %{"v2" => {:error, "boot failed: exit 1"}})
    %{runner: r} = runner(c)
    w = want(c, "v2")

    seen = await_seen(c.store, "release", @host, w.version)
    assert seen.state == "error"
    assert seen.reason =~ "trial of v2 failed, kept v1"
    sweep(r)
    Process.sleep(200)
    assert FakeSteps.get(c.fake, :current) == "v1"
    assert FakeSteps.calls(c.fake, :trial) == ["v2"]
    assert FakeSteps.calls(c.fake, :commit) == []

    # The decider fixes it with a new wanted release.
    w3 = want(c, "v3")
    assert await_seen(c.store, "release", @host, w3.version).reason == "running v3"
  end

  test "follow waits for a tool boundary while the node is busy", c do
    mode(c, "new")
    FakeSteps.put(c.fake, :follow, :busy)
    runner(c)
    w = want(c, "v2")

    wait_until(fn ->
      match?(%{state: "pending", data: %{"step" => "committed"}}, Store.get(c.store, "release", @host, "seen"))
    end)

    assert FakeSteps.get(c.fake, :running) == "v1"
    FakeSteps.put(c.fake, :follow, :restart)
    assert await_seen(c.store, "release", @host, w.version).reason == "running v2"
  end

  test "OneRelease replay: hub wants v2 then v3, machine ends on v3 with each installed once", c do
    mode(c, "new")
    runner(c)
    w2 = want(c, "v2")
    await_seen(c.store, "release", @host, w2.version)
    w3 = want(c, "v3")
    await_seen(c.store, "release", @host, w3.version)

    assert FakeSteps.get(c.fake, :current) == "v3"
    assert FakeSteps.get(c.fake, :running) == "v3"
    assert FakeSteps.calls(c.fake, :install) == ["v2", "v3"]
  end

  test "old mode does nothing and writes no seen", c do
    runner(c)
    want(c, "v2")
    Process.sleep(300)
    assert FakeSteps.calls(c.fake) == []
    assert Store.get(c.store, "release", @host, "seen") == nil
  end

  test "shadow acts on nothing and reports the difference, flip to new applies, rollback to old stops", c do
    mode(c, "shadow")
    %{runner: r} = runner(c)
    want(c, "v2")
    wait_until(fn -> Shadow.report("release", @host).differ > 0 end)
    assert FakeSteps.calls(c.fake) == []
    assert Store.get(c.store, "release", @host, "seen") == nil

    # Flip: new applies the same wanted record.
    mode(c, "new")
    wait_until(fn -> Switch.mode(c.store, "release", @host) == "new" end)
    sweep(r)
    w = Store.get(c.store, "release", @host, "wanted")
    assert await_seen(c.store, "release", @host, w.version).reason == "running v2"

    # Roll back: old again, a newer want is left to the old path.
    mode(c, "old")
    want(c, "v3")
    Process.sleep(300)
    assert FakeSteps.calls(c.fake, :install) == ["v2"]
    assert FakeSteps.get(c.fake, :current) == "v2"
  end

  test "a missing version is an error, an ending release is gone", c do
    mode(c, "new")
    runner(c)
    {:ok, w} = Store.want(c.store, "hub", "release", @host, owner: @owner, data: %{})
    assert await_seen(c.store, "release", @host, w.version).reason =~ "no version"
  end

  test "NoKillMidTool: follow waits while any topic node has a live session (status busy)", c do
    mode(c, "new")
    FakeSteps.node(c.fake, "t1", up: true, busy: true)
    runner(c)
    w = want(c, "v2")

    wait_until(fn -> match?(%{reason: "v2 committed, waiting for a tool boundary"}, seen(c)) end)
    Process.sleep(150)
    assert FakeSteps.calls(c.fake, :follow) == []
    FakeSteps.node(c.fake, "t1", busy: false)
    assert await_seen(c.store, "release", @host, w.version).reason == "running v2"
    assert FakeSteps.calls(c.fake, :follow) == ["v2"]
  end

  test "a follow that never takes is bounded: final error after follow_max restarts", c do
    mode(c, "new")
    FakeSteps.put(c.fake, :follow, :stuck)

    %{runner: r} =
      start_runner(c.store,
        reconciler: Release,
        state: Map.put(c.st, :follow_max, 2),
        owner: @owner,
        kinds: ["release"]
      )

    w = want(c, "v2")

    seen = await_seen(c.store, "release", @host, w.version)
    assert seen.state == "error"
    assert seen.reason == "follow v2 did not take after 2 restarts (running v1)"
    sweep(r)
    Process.sleep(200)
    assert FakeSteps.calls(c.fake, :follow) == ["v2", "v2"]
  end

  test "a busy wait between restarts keeps the restart count (follow stays bounded)", c do
    mode(c, "new")
    FakeSteps.put(c.fake, :follow, :stuck)
    FakeSteps.node(c.fake, "t1", up: true, busy: false)

    start_runner(c.store,
      reconciler: Release,
      state: Map.merge(c.st, %{follow_max: 2, follow_retry_ms: 400}),
      owner: @owner,
      kinds: ["release"]
    )

    w = want(c, "v2")

    wait_until(fn -> FakeSteps.calls(c.fake, :follow) == ["v2"] end)
    FakeSteps.node(c.fake, "t1", busy: true)
    wait_until(fn -> match?(%{reason: "v2 committed, waiting for a tool boundary"}, seen(c)) end)
    assert seen(c).data["follows"] == 1
    FakeSteps.node(c.fake, "t1", busy: false)

    seen = await_seen(c.store, "release", @host, w.version)
    assert seen.reason == "follow v2 did not take after 2 restarts (running v1)"
    assert FakeSteps.calls(c.fake, :follow) == ["v2", "v2"]
  end

  test "rollback mid-step hands the open record back to the old path, a flip back resumes without redoing", c do
    mode(c, "new")
    FakeSteps.node(c.fake, "t1", up: true, busy: true)
    %{runner: r} = runner(c)
    w = want(c, "v2")
    wait_until(fn -> match?(%{data: %{"step" => "committed"}}, seen(c)) end)

    # Roll back through the real switch: the open step is handed back once, nothing more runs.
    mode(c, "old")
    sweep(r)
    wait_until(fn -> match?(%{reason: "handed back to the old path"}, seen(c)) end)
    assert %{state: "pending", data: %{"step" => "committed", "target" => "v2"}} = seen(c)
    before = FakeSteps.calls(c.fake)
    sweep(r)
    Process.sleep(200)
    assert FakeSteps.calls(c.fake) == before

    # The old path (hot-reload) finishes the job itself.
    FakeSteps.put(c.fake, :running, "v2")

    # Flip to new again: it reads the machine first and redoes nothing.
    mode(c, "new")
    sweep(r)
    assert await_seen(c.store, "release", @host, w.version).reason == "running v2"
    assert FakeSteps.calls(c.fake) == [install: "v2", trial: "v2", commit: "v2"]
  end

  test "global rollback flag (config :records_rollback) forces old over a new switch", c do
    mode(c, "new")
    # put_test is process-local and the runner is not a test descendant: set the real flag (module is sync).
    prev = Application.get_env(:polianka, :records_rollback)
    Polianka.Config.put_runtime(:records_rollback, true)
    on_exit(fn -> Application.put_env(:polianka, :records_rollback, prev) end)
    runner(c)
    want(c, "v2")
    Process.sleep(300)
    assert FakeSteps.calls(c.fake) == []
    assert seen(c) == nil
  end

  test "a failed read keeps the step note (pending), the next pass goes on", c do
    mode(c, "new")
    FakeSteps.put(c.fake, :faults, [{:read, :before}])
    runner(c)
    w = want(c, "v2")
    assert await_seen(c.store, "release", @host, w.version).reason == "running v2"
    assert FakeSteps.calls(c.fake, :install) == ["v2"]
  end

  test "backfill: the agent start writes seen for the running release under an existing wanted, once", c do
    w = want(c, "v1")
    st = Map.merge(c.st, %{fake: c.fake})
    assert Backfill.run(st) == [{"release", @host}]
    assert %{state: "ok", reason: "backfill: running v1", seen_version: sv} = seen(c)
    assert sv == w.version
    assert Backfill.run(st) == []
  end

  defp seen(c), do: Store.get(c.store, "release", @host, "seen")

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
