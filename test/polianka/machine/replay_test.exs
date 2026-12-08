defmodule Polianka.Machine.ReplayTest do
  @moduledoc """
  Quint replay (records lane A): traces of `recs.qnt` (proposed design) drive the release and sandbox
  reconcilers one pass at a time against a fake machine, and the store + machine must match the model after
  every step. Fixtures are slimmed ITF traces (only the release/sandbox variables, unchanged steps dropped):

    * `bad_build.json`: v2 fails to start twice and is quarantined, v3 clears it and the sandbox runs again
      (issues 4, 8, 10: OneRelease, OneInstallEach, CrashLoopBounded, QuarantineCleared);
    * `crash_points.json`: a node crash, restart and a release rollout under a busy session.

  Regenerate: `quint run quint/gen/proposed__<scenario>.qnt --main proposed__<scenario> --mbt --out-itf=...`
  in `dev/sessions/records-build`, then keep the release/sandbox variables
  (relWant relSeen installed installs nodeRel actStep failStarts quarantined daemons starting expect tuiOn busy
  bootLeft ending closed knows aHome memTake child).
  """
  use ExUnit.Case, async: false

  import Polianka.Records.ReconcilerKit

  alias Polianka.Machine.{FakeSteps, Release, Sandbox}
  alias Polianka.Records.Store
  alias Polianka.Test.QuintReplay

  @owner "machine:h1"
  @host "h1"
  @t "t1"
  @fixtures Path.join(__DIR__, "fixtures")
  @exit7 {:error, 7, "node did not come up"}

  setup do
    store = start_store(:event_store)
    fake = FakeSteps.new(%{current: "v1", running: "v1", installed: MapSet.new(["v1"])})
    on_exit(fn -> if Process.alive?(fake), do: Agent.stop(fake) end)
    st = %{store: store, host: @host, owner: @owner, steps: FakeSteps, fake: fake, expect_ms: 60_000}
    %{store: store, fake: fake, st: st}
  end

  for name <- ~w(bad_build crash_points spawn_lost end_mid_start) do
    test "replay #{name}", c do
      states = load(unquote(name))
      assert QuintReplay.run(states, mapping(c.st), %{store: c.store, fake: c.fake, st: c.st}) == :ok

      last = List.last(states)
      v = "v#{last["relWant"]}"
      assert %{state: "ok", reason: "running " <> ^v} = Store.get(c.store, "release", @host, "seen")
      # OneInstallEach: no release was installed twice.
      assert FakeSteps.calls(c.fake, :install) |> Enum.frequencies() |> Map.values() |> Enum.all?(&(&1 == 1))
    end
  end

  test "replay catches a machine that diverges from the model (quarantine after 3)", c do
    st = Map.put(c.st, :qmax, 3)

    assert {:error, %{reason: :mismatch, expected: %{quarantined: true}, actual: %{quarantined: false}}} =
             QuintReplay.run(load("bad_build"), mapping(st), %{store: c.store, fake: c.fake, st: st})
  end

  # Gate count: generated traces (slimmed like the fixtures, one JSON per trace) under
  # MACHINE_REPLAY_DIR/<scenario>/*.json, each on a fresh store and machine.
  @tag :replay
  @tag timeout: :infinity
  test "replay generated traces from MACHINE_REPLAY_DIR" do
    dir = System.get_env("MACHINE_REPLAY_DIR") || flunk("set MACHINE_REPLAY_DIR")
    files = Path.wildcard(Path.join(dir, "*/*.json"))
    assert files != []

    failed =
      for file <- files, (res = replay_file(file)) != :ok, do: {Path.relative_to(file, dir), res}

    counts = files |> Enum.frequencies_by(&(&1 |> Path.dirname() |> Path.basename()))
    IO.puts("replayed #{length(files)} traces #{inspect(counts)}, failed #{length(failed)}")

    if out = System.get_env("MACHINE_REPLAY_FAILURES"),
      do: File.write!(out, inspect(failed, limit: :infinity, pretty: true))

    assert Enum.take(failed, 3) == []
  end

  defp replay_file(file) do
    file |> File.read!() |> JSON.decode!() |> Map.fetch!("states") |> replay_states()
  end

  # c14 section 3 item 3: QUINT_TRACES=<dir of full recs.qnt traces, or of scenario dirs>, each cut down to the
  # release/sandbox variables like the fixtures
  @tag :replay
  @tag timeout: :infinity
  test "every trace in QUINT_TRACES replays" do
    failures = QuintReplay.corpus(__MODULE__, "QUINT_TRACES", &(&1 |> slim() |> replay_states()))
    assert failures == []
  end

  @slim ~w(relWant relSeen installed installs nodeRel actStep failStarts quarantined daemons starting expect tuiOn busy
           bootLeft ending closed knows aHome memTake child)
  defp slim(path) do
    path |> QuintReplay.load!() |> Enum.map(&Map.take(&1["s"], @slim)) |> Enum.dedup()
  end

  defp replay_states(states) do
    # passes are synchronous here (no runner), so a private in-memory connection per trace is enough
    {:conn, db} = store = start_store(:conn)
    fake = FakeSteps.new(%{current: "v1", running: "v1", installed: MapSet.new(["v1"])})
    st = %{store: store, host: @host, owner: @owner, steps: FakeSteps, fake: fake, expect_ms: 60_000}

    try do
      states
      |> Enum.map(&Map.put(&1, "mbt::actionTaken", "step"))
      |> QuintReplay.run(mapping(st), %{store: store, fake: fake, st: st})
    after
      Agent.stop(fake)
      Exqlite.Sqlite3.close(db)
    end
  end

  defp load(name) do
    @fixtures
    |> Path.join(name <> ".json")
    |> File.read!()
    |> JSON.decode!()
    |> Map.fetch!("states")
    |> Enum.map(&Map.put(&1, "mbt::actionTaken", "step"))
  end

  defp mapping(st) do
    %{actions: %{"step" => &drive(&1, st)}, project: &project/1, observe: &observe/1}
  end

  # Model -> machine actions, chosen by what changed between two model states.
  defp drive(%{prev: nil, next: n}, st) do
    want_release(st, n)
    want_sandbox(st, n)
    FakeSteps.node(st.fake, @t, lease: n["tuiOn"], busy: n["busy"], up: n["daemons"] > 0)
    pass(Release, st)
    []
  end

  defp drive(%{prev: p, next: n}, st) do
    FakeSteps.node(st.fake, @t, lease: n["tuiOn"], busy: n["busy"])
    if want?(p) != want?(n), do: want_sandbox(st, n)
    release_step(p, n, st) || sandbox_step(p, n, st)
    []
  end

  defp release_step(p, n, st) do
    cond do
      n["relWant"] > p["relWant"] -> want_release(st, n)
      n["installs"] != p["installs"] -> pass(Release, st)
      n["relSeen"] > p["relSeen"] -> for _ <- 1..2, do: pass(Release, st)
      # follow: the machine restarts onto the release, its topic nodes go down with it
      n["nodeRel"] != p["nodeRel"] -> follow(st)
      true -> nil
    end
  end

  defp sandbox_step(p, n, st) do
    cond do
      n["failStarts"] > p["failStarts"] -> fail_start(st)
      # start: the expectation is stored, the start call is in flight (the agent may die before it returns)
      n["starting"] > p["starting"] -> start_in_flight(st)
      # appear: the started node comes up on its own
      n["daemons"] > p["daemons"] -> appear(st, n)
      # stop (not wanted any more) or a node lost with the machine
      n["daemons"] < p["daemons"] -> if want?(n), do: node_down(st), else: pass(Sandbox, st)
      # clearExpect: the expectation of a lost start goes stale
      p["expect"] and not n["expect"] -> pass(Sandbox, Map.put(st, :expect_ms, -1))
      true -> :ok
    end
  end

  defp start_in_flight(st) do
    FakeSteps.update(st.fake, fn w -> %{w | faults: [{:start, :before} | w.faults]} end)

    try do
      pass(Sandbox, st)
    rescue
      RuntimeError -> :crashed_mid_start
    after
      FakeSteps.update(st.fake, fn w -> %{w | faults: List.delete(w.faults, {:start, :before})} end)
    end
  end

  defp appear(st, n) do
    FakeSteps.node(st.fake, @t, up: true)
    if want?(n), do: pass(Sandbox, st)
  end

  defp node_down(st), do: FakeSteps.node(st.fake, @t, up: false)

  defp follow(st) do
    pass(Release, st)
    node_down(st)
    pass(Release, st)
  end

  defp fail_start(st) do
    FakeSteps.update(st.fake, fn w -> put_in(w.start[@t], [@exit7]) end)
    pass(Sandbox, st)
  end

  defp want_release(st, n) do
    data = %{"version" => "v#{n["relWant"]}"}
    {:ok, _} = Store.want(st.store, "hub", "release", @host, owner: @owner, data: data)
  end

  defp want_sandbox(st, n) do
    data = %{"state" => if(want?(n), do: "running", else: "stopped")}
    {:ok, _} = Store.want(st.store, "hub", "sandbox", @t, owner: @owner, topic: @t, data: data)
  end

  # The model's want without quarantine: quarantine is the machine's own seen state, not the hub's wish.
  defp want?(m), do: m["tuiOn"] and not m["ending"] and not m["closed"] and m["knows"] and m["aHome"] == 1

  # One synchronous reconcile pass, as the runner does it.
  defp pass(mod, st) do
    key = hd(keys(mod, st))
    {kind, id} = key
    item = Store.pair(st.store, kind, id)
    result = mod.reconcile(item, mod.fetch(key, st), st)
    {:ok, _} = mod.finish(item, result, %{store: st.store, writer: @owner, key: key})
  end

  defp keys(Release, st), do: Release.keys(st)
  defp keys(Sandbox, _st), do: [{"sandbox", @t}]

  defp project(m) do
    %{
      want: "v#{m["relWant"]}",
      installs: for({v, n} <- m["installs"], n > 0, into: %{}, do: {"v#{v}", n}),
      rel_seen: "v#{m["relSeen"]}",
      node_rel: "v#{m["nodeRel"]}",
      fail_starts: m["failStarts"],
      quarantined: m["quarantined"],
      up: m["daemons"] > 0,
      expect: m["expect"]
    }
  end

  defp observe(%{store: store, fake: fake}) do
    running = FakeSteps.get(fake, :running)
    s = Store.get(store, "sandbox", @t, "seen")
    # Counts belong to the running release: a seen record written for an older one is reset.
    counts = if s && s.data["release"] == running, do: s.data, else: %{}
    up = FakeSteps.get(fake, :nodes)[@t].up

    %{
      want: Store.get(store, "release", @host, "wanted").data["version"],
      installs: FakeSteps.calls(fake, :install) |> Enum.frequencies(),
      rel_seen: FakeSteps.get(fake, :current),
      node_rel: running,
      fail_starts: Map.get(counts, "fail_starts", 0),
      quarantined: Map.get(counts, "quarantined", false),
      up: up,
      # an expectation is moot once its node is up (the next pass drops it)
      expect: not up and s != nil and Map.has_key?(s.data || %{}, "expect")
    }
  end
end
