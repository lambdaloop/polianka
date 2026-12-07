defmodule Polianka.Machine.PropertyTest do
  @moduledoc """
  Kit properties for the machine reconcilers (records lane A, gate 3): a crash at each point between the stored
  step and the action and after it, no hints (pulls and sweeps only), repeated pulls, and the wanted record ending
  mid-action. Each run must end in the wanted state with every action done once (OneInstallEach, SingleDaemon).
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Machine.{FakeSteps, Release, Sandbox}
  alias Polianka.Records.{Runner, Store, Switch}

  @owner "machine:h1"
  @host "h1"
  @t "t1"

  setup do
    store = start_store(:event_store)
    fake = FakeSteps.new(%{current: "v1", running: "v1", installed: MapSet.new(["v1"])})
    on_exit(fn -> if Process.alive?(fake), do: Agent.stop(fake) end)
    st = %{store: store, host: @host, owner: @owner, steps: FakeSteps, fake: fake, expect_ms: 150, follow_retry_ms: 50}
    %{store: store, fake: fake, st: st}
  end

  defp runner(c, mod, kind) do
    start_runner(c.store,
      reconciler: mod,
      state: c.st,
      owner: @owner,
      kinds: [kind],
      hint_filter: fn _ -> false end,
      pull_ms: 30,
      sweep_ms: 100,
      max_crashes: 5
    )
  end

  defp seen(c, kind, id), do: Store.get(c.store, kind, id, "seen")

  defp wait_until(fun, n \\ 500) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, n - 1)
    end
  end

  @release_faults [
    {:read, :before},
    {:install, :before},
    {:install, :after},
    {:trial, :before},
    {:commit, :before},
    {:commit, :after},
    {:follow, :before}
  ]

  for fault <- @release_faults do
    @fault fault
    test "release reaches the wanted version with a crash at #{inspect(fault)}, no hints, repeated pulls", c do
      {:ok, _} = Switch.set(c.store, "lili", "release", @host, "new")
      FakeSteps.put(c.fake, :faults, [@fault])
      %{runner: r} = runner(c, Release, "release")
      {:ok, _} = Store.want(c.store, "hub", "release", @host, owner: @owner, data: %{"version" => "v2"})
      for _ <- 1..5, do: Runner.pull(r)

      wait_until(fn -> match?(%{state: "ok", reason: "running v2"}, seen(c, "release", @host)) end)
      assert FakeSteps.calls(c.fake, :install) == ["v2"]
      assert FakeSteps.calls(c.fake, :commit) == ["v2"]
      assert FakeSteps.get(c.fake, :running) == "v2"
    end
  end

  @sandbox_faults [{:read, :before}, {:start, :before}, {:start, :after}]

  for fault <- @sandbox_faults do
    @fault fault
    test "sandbox runs one node with a crash at #{inspect(fault)}, no hints, repeated pulls", c do
      {:ok, _} = Switch.set(c.store, "lili", "sandbox", @t, "new")
      FakeSteps.node(c.fake, @t, lease: true)
      FakeSteps.put(c.fake, :faults, [@fault])
      %{runner: r} = runner(c, Sandbox, "sandbox")
      {:ok, _} = Store.want(c.store, "hub", "sandbox", @t, owner: @owner, topic: @t, data: %{"state" => "running"})
      for _ <- 1..5, do: Runner.pull(r)

      wait_until(fn -> match?(%{state: "ok", reason: "running"}, seen(c, "sandbox", @t)) end)
      assert FakeSteps.calls(c.fake, :start) == [@t]
      assert FakeSteps.get(c.fake, :max_in_flight) == 1
    end
  end

  # The runner's crash write keeps seen data (runner.ex crash_seen): one counted failure, then a start that fails and
  # crashes the pass before its result is written. The count survives the crash, so the next failure quarantines.
  # A crash write that dropped seen data would reset the count, and the fourth start (`:ok`) would bring a node up.
  test "sandbox: a crash right after a failed start does not lose the failure count", c do
    {:ok, _} = Switch.set(c.store, "lili", "sandbox", @t, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    err = {:error, 7, "node did not come up"}
    FakeSteps.put(c.fake, :start, %{@t => [err, {:crash, err}, err]})
    runner(c, Sandbox, "sandbox")
    {:ok, _} = Store.want(c.store, "hub", "sandbox", @t, owner: @owner, topic: @t, data: %{"state" => "running"})

    wait_until(fn -> match?(%{reason: "quarantined after 2" <> _}, seen(c, "sandbox", @t)) end)
    assert FakeSteps.calls(c.fake, :start) == [@t, @t, @t]
    refute FakeSteps.get(c.fake, :nodes)[@t].up
  end

  test "sandbox: wanted ends mid-start, the node is stopped and seen gone", c do
    {:ok, _} = Switch.set(c.store, "lili", "sandbox", @t, "new")
    FakeSteps.node(c.fake, @t, lease: true)
    FakeSteps.put(c.fake, :start_delay, 150)
    runner(c, Sandbox, "sandbox")
    {:ok, _} = Store.want(c.store, "hub", "sandbox", @t, owner: @owner, topic: @t, data: %{"state" => "running"})
    wait_until(fn -> FakeSteps.calls(c.fake, :start) == [@t] end)
    {:ok, _} = Store.finish(c.store, "hub", "sandbox", @t, "topic closed")

    wait_until(fn -> match?(%{state: "gone"}, seen(c, "sandbox", @t)) end)
    assert FakeSteps.calls(c.fake, :start) == [@t]
    refute FakeSteps.get(c.fake, :nodes)[@t].up
  end

  test "release: wanted ends mid-step, seen gone and no further step", c do
    {:ok, _} = Switch.set(c.store, "lili", "release", @host, "new")
    # a busy session holds the release at the tool boundary, after commit and before follow
    FakeSteps.node(c.fake, @t, up: true, busy: true)
    runner(c, Release, "release")
    {:ok, _} = Store.want(c.store, "hub", "release", @host, owner: @owner, data: %{"version" => "v2"})
    wait_until(fn -> match?(%{reason: "v2 committed, waiting for a tool boundary"}, seen(c, "release", @host)) end)
    {:ok, _} = Store.finish(c.store, "hub", "release", @host, "no longer wanted")
    FakeSteps.node(c.fake, @t, busy: false)

    wait_until(fn -> match?(%{state: "gone"}, seen(c, "release", @host)) end)
    Process.sleep(150)
    assert FakeSteps.calls(c.fake, :follow) == []
  end
end
