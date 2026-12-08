defmodule Polianka.Records.RequestsTest do
  # one named fake world per test: not async
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Monitors, Record, Requests, Runner, Store}
  alias Polianka.Records.Requests.{Adhoc, Edge, Gate, Handoff, Land, Prune, SessionRun, Spawn}
  alias Polianka.TestWait

  @t "t1"
  @node "node:t1"

  defmodule World do
    @moduledoc "Fake world for lane E reconcilers: one named agent, effects counted by name."
    def start(init \\ %{}) do
      {:ok, _} = Agent.start(fn -> Map.merge(%{calls: [], main: MapSet.new(), crash: %{}}, init) end, name: __MODULE__)
      ExUnit.Callbacks.on_exit(fn -> if Process.whereis(__MODULE__), do: Agent.stop(__MODULE__) end)
    end

    def get(k, d \\ nil), do: Agent.get(__MODULE__, &Map.get(&1, k, d))
    def put(k, v), do: Agent.update(__MODULE__, &Map.put(&1, k, v))
    def calls(name), do: Agent.get(__MODULE__, fn s -> Enum.count(s.calls, &(&1 == name)) end)
    def call(name), do: Agent.update(__MODULE__, &%{&1 | calls: [name | &1.calls]})

    # raise once at `point` when armed (a crash at a half-done point)
    def maybe_crash(point) do
      if Agent.get_and_update(__MODULE__, fn s -> {s.crash[point], %{s | crash: Map.delete(s.crash, point)}} end),
        do: raise("injected crash at #{point}")
    end
  end

  defmodule FakeLand do
    @moduledoc false
    alias Polianka.Records.RequestsTest.World

    def check(d) do
      World.call({:check, d["name"]})
      if d["bad"], do: {:error, d["bad"]}, else: {:ok, %{"tip" => "tip-" <> d["name"]}}
    end

    def merged?(d), do: MapSet.member?(World.get(:main), d["tip"])

    def merge(d) do
      World.call({:merge, d["name"]})

      case World.get(:hold) do
        nil ->
          :ok

        p ->
          send(p, {:merging, d["name"], self()})
          receive(do: (:go -> :ok))
      end

      World.put(:main, MapSet.put(World.get(:main), d["tip"]))
      # crash after the side effect, before the record says merged
      World.maybe_crash(:after_merge)
      {:ok, %{"sha" => "sha-" <> d["name"]}}
    end

    def removed?(d), do: d["name"] in World.get(:removed, [])

    def remove(d) do
      World.call({:remove, d["name"]})
      World.put(:removed, [d["name"] | World.get(:removed, [])])
      World.maybe_crash(:after_remove)
      :ok
    end
  end

  defmodule FakeAdhoc do
    @moduledoc false
    alias Polianka.Records.RequestsTest.World
    # the policy comes from the test world (the topic's config), never from the ask's data
    def policy(r), do: World.get({:policy, r.data["action"]}, :lili)

    def run(r, key) do
      World.call({:run, r.data["action"]})
      World.call({:key, key})
      {:ok, "ran " <> r.data["action"]}
    end

    def open_card(r), do: World.call({:card, r.id}) && :ok
    def ask_manager(r), do: World.call({:ask_manager, r.id}) && :ok
    def close_card(r), do: World.call({:close_card, r.id}) && :ok
  end

  defmodule FakeSpawn do
    @moduledoc false
    alias Polianka.Records.RequestsTest.World
    def live?(d), do: d["session"] in World.get(:live, [])
    def attached?(_d), do: World.get(:attached, false)
    def start(d), do: World.call({:start, d["session"]}) && {:ok, %{"started" => true}}
    def busy?(_d), do: World.get(:busy, false)
    def handoff(d), do: World.call({:handoff, d["session"]}) && {:ok, %{"handed_off" => true}}
    def gone?(d), do: d["name"] in World.get(:removed, [])
    def status(sid), do: World.get({:run, sid}, "stopped")
    def stop(sid, why), do: World.call({:stop, sid}) && World.put({:run, sid}, why) && :ok
  end

  defmodule FakePrune do
    @moduledoc false
    alias Polianka.Records.RequestsTest.World
    def gone?(d), do: d["name"] in World.get(:removed, [])

    def remove(d) do
      World.call({:remove, d["name"]})

      if d["name"] in World.get(:dirty, []),
        do: {:refused, "worktree has uncommitted files", %{"removed" => false, "dirty" => true, "files" => ["x"]}},
        else: {:ok, %{"removed" => true}}
    end
  end

  defmodule FakeRun do
    @moduledoc false
    alias Polianka.Records.RequestsTest.World
    def status(sid), do: World.get({:run, sid}, "stopped")

    def apply(sid, run, cmd) do
      if run != "running" and World.get({:busy, sid}, false),
        do: World.call({:busy_seen, sid}) && {:error, :busy},
        else: applied(sid, run, cmd)
    end

    defp applied(sid, run, cmd) do
      World.call({:apply, sid, cmd["op"]})
      World.put({:cmd, sid}, cmd)

      # a test holds the apply: tell it, then wait for :go (or never come back: the runner's timeout kills it)
      case World.get({:hold, cmd["op"]}) do
        nil ->
          :ok

        p ->
          send(p, {:applying, cmd["op"], self()})
          receive(do: (:go -> :ok))
      end

      case World.get({:refuse, cmd["op"]}) do
        nil -> World.put({:run, sid}, run) && {:ok, %{"op" => cmd["op"]}}
        why -> {:error, why}
      end
    end

    def stop(sid, _why), do: World.call({:stop, sid}) && World.put({:run, sid}, "stopped") && :ok
  end

  setup do
    World.start()
    store = start_store(:event_store)
    %{store: store}
  end

  defp runner(store, mod, kinds, fx, extra \\ []),
    do: start_runner(store, [reconciler: mod, kinds: kinds, state: %{store: store, fx: fx}] ++ extra)

  describe "land (issue 5)" do
    test "runs the step machine once, records the result and wakes the manager", %{store: s} do
      runner(s, Land, ["land"], FakeLand)
      {:ok, r} = Land.submit(s, "session:s1", @t, "L1", %{"name" => "a", "repo" => "r", "manager" => "m1"})
      assert r.state == "new" and r.data["effect_key"] == "land:L1" and r.parent == "topic_home:t1"

      done = await_request_state(s, "land", "L1", "done")
      assert done.reason == "landed"
      assert done.data["result"]["sha"] == "sha-a" and done.data["result"]["removed"]
      assert World.calls({:merge, "a"}) == 1 and World.calls({:remove, "a"}) == 1

      wake = await_request_state(s, "wake", "land:L1", "new")
      assert wake.data["session"] == "m1" and wake.data["line"] =~ "done"
    end

    test "a failed check is a failed record, and the manager still wakes", %{store: s} do
      runner(s, Land, ["land"], FakeLand)
      Land.submit(s, "session:s1", @t, "L2", %{"name" => "b", "repo" => "r", "bad" => "dirty", "manager" => "m1"})
      failed = await_request_state(s, "land", "L2", "failed")
      assert failed.reason == "check failed: dirty"
      assert World.calls({:merge, "b"}) == 0
      assert %Record{} = await_request_state(s, "wake", "land:L2", "new")
    end

    for point <- [:after_merge, :after_remove] do
      test "a crash #{point} resumes from the stored step and merges once", %{store: s} do
        World.put(:crash, %{unquote(point) => true})
        runner(s, Land, ["land"], FakeLand)
        Land.submit(s, "session:s1", @t, "L3", %{"name" => "c", "repo" => "r"})
        done = await_request_state(s, "land", "L3", "done")
        assert done.data["result"]["removed"]
        assert World.calls({:merge, "c"}) == 1
        assert World.calls({:remove, "c"}) == 1
      end
    end

    test "one live land per repo; the next waits and is woken (OneLive, OneMergeEach)", %{store: s} do
      World.put(:hold, self())
      runner(s, Land, ["land"], FakeLand)
      Land.submit(s, "session:s1", @t, "A", %{"name" => "a", "repo" => "r"})
      assert_receive {:merging, "a", pid}, 5_000
      Land.submit(s, "session:s2", @t, "B", %{"name" => "b", "repo" => "r"})
      b = await_request_state(s, "land", "B", "accepted")
      Process.sleep(300)
      assert Store.get(s, "land", "B", "request").state == "accepted"
      assert b.data["step"] == "checked"
      World.put(:hold, nil)
      send(pid, :go)
      await_request_state(s, "land", "A", "done")
      await_request_state(s, "land", "B", "done")
      assert World.calls({:merge, "a"}) == 1 and World.calls({:merge, "b"}) == 1
    end
  end

  describe "adhoc (issue 11)" do
    setup %{store: s} do
      runner(s, Adhoc, ["adhoc"], FakeAdhoc)
      :ok
    end

    test "undeclared: waits for lili with a card; a manager decision is ignored (BUG_MANAGER_ANY)", %{store: s} do
      Adhoc.submit(s, "session:s1", @t, "X1", %{"action" => "push"})
      r = await_request_state(s, "adhoc", "X1", "accepted")
      assert r.reason == "waiting for lili" and World.calls({:card, "X1"}) == 1

      {:ok, _} = Adhoc.decide(s, "manager:m1", @t, "X1", :accept)
      await_request_state(s, "adhoc", "X1:ok:manager:m1", "done")
      Process.sleep(300)
      # the decision woke the ask (accepted -> running is the only wake the store allows), the pass found no
      # authorized verdict: no run step, no run
      x1 = Store.get(s, "adhoc", "X1", "request")
      assert x1.state in ["accepted", "running"] and x1.data["step"] != "run"
      assert World.calls({:run, "push"}) == 0
    end

    test "undeclared: lili accepts, it runs once and the card closes", %{store: s} do
      Adhoc.submit(s, "session:s1", @t, "X2", %{"action" => "push"})
      await_request_state(s, "adhoc", "X2", "accepted")
      {:ok, _} = Adhoc.decide(s, "lili", @t, "X2", :accept)
      done = await_request_state(s, "adhoc", "X2", "done")
      assert done.data["result"] == "ran push" and done.reason == "accepted by lili"
      assert World.calls({:run, "push"}) == 1 and World.calls({:close_card, "X2"}) == 1
      assert World.calls({:key, "adhoc:X2"}) == 1
    end

    test "declared or granted in the ask's own data counts for nothing (B1)", %{store: s} do
      Adhoc.submit(s, "session:s1", @t, "X9", %{"action" => "push", "declared" => true, "grant" => "g1"})
      r = await_request_state(s, "adhoc", "X9", "accepted")
      assert r.reason == "waiting for lili" and World.calls({:card, "X9"}) == 1
      {:ok, _} = Adhoc.decide(s, "manager:m1", @t, "X9", :accept)
      Process.sleep(300)
      assert World.calls({:run, "push"}) == 0
    end

    test "a squatted decision id decides nothing; the decider gets the next id", %{store: s} do
      Adhoc.submit(s, "session:s1", @t, "X10", %{"action" => "push"})
      await_request_state(s, "adhoc", "X10", "accepted")
      # a manager writes the id lili would use, with an accept
      {:ok, _} =
        Requests.submit(s, "manager:m1", "adhoc", Adhoc.decision_id("X10", "lili"),
          topic: @t,
          parent: "adhoc:X10",
          data: %{"decides" => "X10", "verdict" => "accept"}
        )

      Process.sleep(300)
      assert World.calls({:run, "push"}) == 0
      {:ok, d} = Adhoc.decide(s, "lili", @t, "X10", :reject)
      assert d.id == Adhoc.decision_id("X10", "lili") <> ":2"
      assert await_request_state(s, "adhoc", "X10", "cancelled").reason == "rejected by lili"
      assert World.calls({:close_card, "X10"}) == 1
    end

    test "declared: manager decides, no card for lili (NoLiliForDeclared)", %{store: s} do
      World.put({:policy, "fix"}, :manager)
      Adhoc.submit(s, "session:s1", @t, "X3", %{"action" => "fix"})
      r = await_request_state(s, "adhoc", "X3", "accepted")
      assert r.reason == "waiting for manager" and World.calls({:card, "X3"}) == 0
      {:ok, _} = Adhoc.decide(s, "manager:m1", @t, "X3", :reject)
      c = await_request_state(s, "adhoc", "X3", "cancelled")
      assert c.reason == "rejected by manager:m1" and World.calls({:run, "fix"}) == 0
    end

    test "a session with a grant runs itself; other senders are refused by the store", %{store: s} do
      World.put({:policy, "ls"}, {:grant, "g1"})
      Adhoc.submit(s, "session:s1", @t, "X4", %{"action" => "ls"})
      assert await_request_state(s, "adhoc", "X4", "done").reason == "grant g1"
      assert {:error, :not_sender} = Adhoc.submit(s, "machine:h", @t, "X5", %{"action" => "ls"})
    end

    test "the sender withdraws an ask and the card closes (StaleCardNeverBlocks)", %{store: s} do
      Adhoc.submit(s, "session:s1", @t, "X6", %{"action" => "push"})
      await_request_state(s, "adhoc", "X6", "accepted")
      {:ok, c} = Requests.cancel(s, "session:s1", "adhoc", "X6", "cancelled by sender", fx: FakeAdhoc)
      assert c.state == "cancelled"
      assert World.calls({:close_card, "X6"}) == 1
      assert {:ok, :duplicate} = Requests.result(s, @node, {"adhoc", "X6"}, "done", "late")
    end

    test "closing the topic closes the open ask's card (rule 8, StaleCardNeverBlocks)", %{store: s} do
      Adhoc.submit(s, "session:s1", @t, "X7", %{"action" => "push"})
      await_request_state(s, "adhoc", "X7", "accepted")
      assert "adhoc:X7" in Requests.close_topic(s, @node, @t, "cancelled: topic closed", fx: FakeAdhoc)
      assert World.calls({:close_card, "X7"}) == 1
      assert Requests.get(s, "adhoc", "X7").state == "cancelled"
    end

    test "edge commands filled from the log are never run or carded here", %{store: s} do
      {:ok, _} =
        Requests.submit(s, "hub", "adhoc", "E1", topic: @t, data: %{"via" => "cmd_log", "action" => "push"})

      Process.sleep(300)
      assert Requests.get(s, "adhoc", "E1").state == "new"
      assert World.calls({:card, "E1"}) == 0
    end
  end

  describe "spawn, handoff, prune (issue 4)" do
    test "spawn waits while the topic boots, starts once it is attached", %{store: s} do
      %{runner: run} = runner(s, Spawn, ["spawn"], FakeSpawn)
      {:ok, _} = Spawn.submit(s, "manager:m1", @t, "s9")
      assert await_request_state(s, "spawn", "s9", "accepted").reason == "topic_not_running"
      assert {:ok, _} = Spawn.submit(s, "manager:m1", @t, "s9")
      World.put(:attached, true)
      Runner.sweep(run)
      assert await_request_state(s, "spawn", "s9", "done").reason == "started"
      assert World.calls({:start, "s9"}) == 1
    end

    test "spawn of a live session is done without a start", %{store: s} do
      World.put(:live, ["s8"])
      runner(s, Spawn, ["spawn"], FakeSpawn)
      Spawn.submit(s, "manager:m1", @t, "s8")
      assert await_request_state(s, "spawn", "s8", "done").reason == "already live"
      assert World.calls({:start, "s8"}) == 0
    end

    test "handoff after_task waits while busy; never is done at once", %{store: s} do
      World.put(:busy, true)
      %{runner: run} = runner(s, Handoff, ["handoff"], FakeSpawn)
      Handoff.submit(s, "session:s1", @t, "s1", %{"when" => "after_task"})
      Handoff.submit(s, "session:s2", @t, "s2", %{"when" => "never"})
      assert await_request_state(s, "handoff", "s2:handoff", "done").reason == "never"
      await_request_state(s, "handoff", "s1:handoff", "accepted")
      World.put(:busy, false)
      Runner.sweep(run)
      assert await_request_state(s, "handoff", "s1:handoff", "done").reason == "handed off"
      assert World.calls({:handoff, "s1"}) == 1
    end

    test "prune of a removed tree is done once (OneRunEach, PruneDone)", %{store: s} do
      World.put(:removed, ["w1"])
      runner(s, Prune, ["prune"], FakePrune)
      {:ok, _} = Prune.submit(s, "session:s1", @t, "w1", %{})
      assert await_request_state(s, "prune", Prune.id(@t, "w1"), "done").reason == "already removed"
      assert World.calls({:remove, "w1"}) == 0
    end

    test "prune removes once per ask, with no switch record", %{store: s} do
      %{runner: run} = runner(s, Prune, ["prune"], FakePrune)
      {:ok, _} = Prune.submit(s, "session:s1", @t, "w2", %{}, id: "ask-1")
      assert await_request_state(s, "prune", "ask-1", "done").data["result"] == %{"removed" => true}
      {:ok, _} = Prune.submit(s, "session:s1", @t, "w2", %{}, id: "ask-1")
      Runner.sweep(run)
      assert Requests.get(s, "prune", "ask-1").state == "done"
      assert World.calls({:remove, "w2"}) == 1
    end

    test "prune of a dirty tree fails with the files and is not retried", %{store: s} do
      World.put(:dirty, ["w3"])
      %{runner: run} = runner(s, Prune, ["prune"], FakePrune)
      {:ok, _} = Prune.submit(s, "session:s1", @t, "w3", %{}, id: "ask-3")
      r = await_request_state(s, "prune", "ask-3", "failed")
      assert r.reason == "worktree has uncommitted files"
      assert r.data["result"]["files"] == ["x"]
      Runner.sweep(run)
      assert World.calls({:remove, "w3"}) == 1
    end
  end

  describe "each kind acts on its request" do
    @kinds [
      {"land", Land, ["land"], FakeLand},
      {"spawn", Spawn, ["spawn"], FakeSpawn},
      {"handoff", Handoff, ["handoff"], FakeSpawn},
      {"adhoc", Adhoc, ["adhoc"], FakeAdhoc}
    ]

    defp ask!(s, "land", n), do: ok_id(Land.submit(s, "session:s1", @t, n, %{"name" => n, "repo" => "r"}))
    defp ask!(s, "spawn", n), do: ok_id(Spawn.submit(s, "manager:m1", @t, n))
    defp ask!(s, "handoff", n), do: ok_id(Handoff.submit(s, "session:s1", @t, n, %{"when" => "never"}))
    defp ask!(s, "adhoc", n), do: ok_id(Adhoc.submit(s, "lili", @t, n, %{"action" => "push"}))

    defp ok_id({:ok, r}), do: r.id

    for {kind, mod, kinds, fx} <- @kinds do
      test "#{kind}", %{store: s} do
        World.put(:live, ["a"])
        World.put(:removed, ["a"])
        kind = unquote(kind)
        %{runner: run} = runner(s, unquote(mod), unquote(kinds), unquote(fx))

        a = ask!(s, kind, "a")
        Runner.sweep(run)
        assert await_request_state(s, kind, a, "done")
      end
    end

    test "hints dropped: the poll still finishes the land", %{store: s} do
      runner(s, Land, ["land"], FakeLand, hint_filter: drop_hints(:all))
      Land.submit(s, "session:s1", @t, "H1", %{"name" => "h", "repo" => "r"})
      assert await_request_state(s, "land", "H1", "done").reason == "landed"
      assert World.calls({:merge, "h"}) == 1
    end
  end

  describe "records (rules 7, 8; issue 3)" do
    test "a repeated result is the same row", %{store: s} do
      {:ok, _} = Land.submit(s, "session:s1", @t, "R1", %{"name" => "a"})
      assert {:ok, %Record{state: "failed"}} = Requests.result(s, @node, {"land", "R1"}, "failed", "x", "boom")
      assert {:ok, :duplicate} = Requests.result(s, @node, {"land", "R1"}, "failed", "x", "boom")
      assert {:ok, :duplicate} = Requests.result(s, @node, {"land", "R1"}, "done", "y")
      assert Requests.get(s, "land", "R1").reason == "boom"
    end

    test "another writer cannot take an id", %{store: s} do
      {:ok, _} = Land.submit(s, "session:s1", @t, "R2", %{"name" => "a"})
      assert {:error, :id_taken} = Land.submit(s, "session:s2", @t, "R2", %{"name" => "a"})
    end

    test "closing a topic cancels its open requests, children first", %{store: s} do
      {:ok, _} = Adhoc.submit(s, "session:s1", @t, "C1", %{"action" => "x"})
      {:ok, _} = Adhoc.decide(s, "lili", @t, "C1", :accept)
      {:ok, _} = Land.submit(s, "session:s1", @t, "C2", %{"name" => "a"})
      ids = Requests.close_topic(s, @node, @t)
      assert hd(ids) == "adhoc:C1:ok:lili"
      assert Enum.sort(ids) == ["adhoc:C1", "adhoc:C1:ok:lili", "land:C2"]
      assert Requests.open(s, topic: @t) == []
      assert Requests.get(s, "land", "C2").reason == "cancelled: topic closed"
    end
  end

  describe "session_run" do
    test "each wanted version is applied once, with no switch", %{store: s} do
      %{runner: run} = runner(s, SessionRun, ["session_run"], FakeRun)
      {:ok, w} = SessionRun.want(s, "manager:m1", @t, "s1", "running")
      seen = await_seen(s, "session_run", "s1", w.version)
      assert seen.state == "ok" and seen.data["run"] == "running" and seen.data["reply"] == %{"op" => "resume"}
      assert World.get({:cmd, "s1"})["records_request"] == "session_run:s1"

      # something else stops it later: the applied version is not fought back
      World.put({:run, "s1"}, "stopped")
      Runner.sweep(run)

      {:ok, w2} =
        SessionRun.want(s, "hub", @t, "s1", "stopped", %{"cmd" => %{"op" => "kill", "reason" => "r"}, "cmd_id" => "c9"})

      seen = await_seen(s, "session_run", "s1", w2.version)
      assert seen.data["cmd_id"] == "c9" and World.get({:cmd, "s1"})["reason"] == "r"
      assert World.calls({:apply, "s1", "resume"}) == 1 and World.calls({:apply, "s1", "kill"}) == 1

      {:ok, _} = Store.finish(s, "manager:m1", "session_run", "s1", "killed")
      assert await_seen(s, "session_run", "s1", w2.version + 1).state == "gone"
    end

    test "a command the runtime refuses is seen refused and not retried", %{store: s} do
      World.put({:refuse, "pause"}, "session is not live")
      %{runner: run} = runner(s, SessionRun, ["session_run"], FakeRun)
      {:ok, w} = SessionRun.want(s, "manager:m1", @t, "s2", "paused")
      seen = await_seen(s, "session_run", "s2", w.version)
      assert seen.state == "refused" and seen.reason == "session is not live"
      Runner.sweep(run)
      {:ok, w3} = SessionRun.want(s, "manager:m1", @t, "s3", "running")
      assert await_seen(s, "session_run", "s3", w3.version).state == "ok"
      assert World.calls({:apply, "s2", "pause"}) == 1
    end
  end

  describe "session_run: once per command (OneRunEach)" do
    defp held_runner(s, extra \\ %{}),
      do:
        start_runner(s,
          reconciler: SessionRun,
          kinds: ["session_run"],
          state: Map.merge(%{store: s, fx: FakeRun}, extra),
          run_timeout_ms: 200
        )

    test "a pass that outlives the runner timeout is not applied again, and is confirmed", %{store: s} do
      World.put({:hold, "resume"}, self())
      held_runner(s)
      {:ok, w} = SessionRun.want(s, "hub", @t, "r1", "running", %{"cmd_id" => "c1"})
      assert_receive {:applying, "resume", _}, 5_000

      # the pass is killed at 200 ms; the next passes find the in-flight note and wait
      p =
        TestWait.until(fn ->
          match?(%{state: "pending", reason: "resume" <> _}, Store.get(s, "session_run", "r1", "seen"))
        end)

      assert p
      seen = Store.get(s, "session_run", "r1", "seen")
      assert seen.data["effect_key"] == "session_run:r1:c1" and seen.data["started_v"] == w.version
      assert seen.seen_version < w.version and seen.reason =~ "not applied again"

      # the resume lands after all: confirmed, never applied twice
      World.put({:run, "r1"}, "running")
      seen = await_seen(s, "session_run", "r1", w.version)
      assert seen.state == "ok" and seen.reason =~ "confirmed"
      assert World.calls({:apply, "r1", "resume"}) == 1
    end

    test "an in-flight command that never shows up is refused with the reason, not applied again", %{store: s} do
      World.put({:hold, "pause"}, self())
      held_runner(s, %{confirm_ms: 500})
      {:ok, w} = SessionRun.want(s, "hub", @t, "r2", "paused", %{"cmd_id" => "c2"})
      assert_receive {:applying, "pause", _}, 5_000
      seen = await_seen(s, "session_run", "r2", w.version)
      assert seen.state == "refused" and seen.reason =~ "not confirmed"
      assert World.calls({:apply, "r2", "pause"}) == 1
    end

    test "a want past its deadline is refused stale with the reason, never applied late", %{store: s} do
      past = System.os_time(:millisecond) - 1_000
      extra = %{"cmd" => %{"op" => "pause"}, "cmd_id" => "h9"}
      {:ok, w} = SessionRun.want(s, "hub", @t, "r3", "paused", Map.put(extra, :deadline_ms, past - 60_000))
      # nobody has answered it yet: the monitor flags it
      assert [_] = Monitors.check("DeadlineHasReason", Store.list(s), %{store: "s", grace_ms: 0})
      runner(s, SessionRun, ["session_run"], FakeRun)
      seen = await_seen(s, "session_run", "r3", w.version)
      assert seen.state == "refused" and seen.reason =~ "stale"
      assert World.calls({:apply, "r3", "pause"}) == 0
      assert Monitors.check("DeadlineHasReason", Store.list(s), %{store: "s", grace_ms: 0}) == []

      # the link resends the same command: the caller reads the refusal and its reason
      r =
        Gate.handle(
          %{"op" => "pause", "session" => "r3", "topic" => @t, "cmd_id" => "h9"},
          &direct/1,
          store: s
        )

      assert r["accepted"] == false and r["error"] =~ "stale" and r["cmd_id"] == "h9"
    end
  end

  describe "session_run: a stop waits while the session is busy (canStop)" do
    test "a pause on a busy session stays pending with the reason, then applies once when idle", %{store: s} do
      World.put({:run, "b1"}, "running")
      World.put({:busy, "b1"}, true)
      start_runner(s, reconciler: SessionRun, kinds: ["session_run"], state: %{store: s, fx: FakeRun}, pending_ms: 50)
      {:ok, w} = SessionRun.want(s, "hub", @t, "b1", "paused", %{"cmd_id" => "p1"})

      assert TestWait.until(fn -> match?(%{state: "pending", reason: "waiting: session busy" <> _}, seen(s, "b1")) end)
      # asked again while busy (not a final refusal), and nothing applied
      assert TestWait.until(fn -> World.calls({:busy_seen, "b1"}) >= 2 end)
      assert World.calls({:apply, "b1", "pause"}) == 0
      assert seen(s, "b1").seen_version < w.version

      World.put({:busy, "b1"}, false)
      done = await_seen(s, "session_run", "b1", w.version)
      assert done.state == "ok" and World.get({:run, "b1"}) == "paused"
      assert World.calls({:apply, "b1", "pause"}) == 1
    end

    test "the gate's caller gets a queued ack, not a refusal, while the session is busy", %{store: s} do
      World.put({:run, "b2"}, "running")
      World.put({:busy, "b2"}, true)
      start_runner(s, reconciler: SessionRun, kinds: ["session_run"], state: %{store: s, fx: FakeRun}, pending_ms: 50)
      cmd = %{"op" => "kill", "session" => "b2", "topic" => @t, "cmd_id" => "k1"}
      r = Gate.handle(cmd, fn _ -> flunk("no direct apply") end, store: s, wait_ms: 300)
      assert r["accepted"] == true and r["queued"] == true and r["cmd_id"] == "k1"

      World.put({:busy, "b2"}, false)
      assert TestWait.until(fn -> World.calls({:apply, "b2", "kill"}) == 1 end)
      # the resend after it ran reads the command's own answer
      r = Gate.handle(cmd, fn _ -> flunk("no direct apply") end, store: s, wait_ms: 2_000)
      assert r["accepted"] == true and r["cmd_id"] == "k1"
    end

    defp seen(s, sid), do: Store.get(s, "session_run", sid, "seen")
  end

  describe "lifecycle commands through the gate (session_run want)" do
    defp direct(cmd), do: World.call({:direct, cmd["op"]}) && %{"accepted" => true, "direct" => true}

    test "a kill is the want, applied once by the runner, answered with its reply", %{store: s} do
      runner(s, SessionRun, ["session_run"], FakeRun)
      cmd = %{"op" => "kill", "session" => "g1", "topic" => @t, "cmd_id" => "hub-1", "reason" => "done"}
      r = Gate.handle(cmd, &direct/1, store: s)
      assert r["accepted"] == true and r["op"] == "kill" and r["cmd_id"] == "hub-1"
      w = Store.get(s, "session_run", "g1", "wanted")
      assert w.data["run"] == "stopped" and w.data["cmd_id"] == "hub-1" and w.data["cmd"]["reason"] == "done"

      # the link resends the same command: same want, not applied again
      assert Gate.handle(cmd, &direct/1, store: s)["accepted"] == true
      assert Store.get(s, "session_run", "g1", "wanted").version == w.version
      assert World.calls({:apply, "g1", "kill"}) == 1 and World.calls({:direct, "kill"}) == 0
    end

    test "a refused command answers its error", %{store: s} do
      World.put({:refuse, "resume"}, "topic is closed")
      runner(s, SessionRun, ["session_run"], FakeRun)
      r = Gate.handle(%{"op" => "resume", "session" => "g2", "topic" => @t, "wait" => false}, &direct/1, store: s)
      assert r["accepted"] == false and r["error"] == "topic is closed"
    end

    test "the runner's own command and a command with no store run directly", %{store: s} do
      own = %{"op" => "pause", "session" => "g3", "records_request" => "session_run:g3"}
      assert Gate.handle(own, &direct/1, store: s)["direct"]
      assert Gate.handle(%{"op" => "pause", "session" => "g3"}, &direct/1, store: nil)["direct"]
      assert Store.get(s, "session_run", "g3", "wanted") == nil
    end

    test "with no runner the caller gets a queued ack after its wait", %{store: s} do
      r = Gate.handle(%{"op" => "pause", "session" => "g4", "topic" => @t}, &direct/1, store: s, wait_ms: 200)
      assert r["accepted"] == true and r["queued"] == true and is_integer(r["deadline_ms"])
      assert Store.get(s, "session_run", "g4", "wanted").data["run"] == "paused"
    end

    test "two commands for one session at once each apply in turn, with their own answers", %{store: s} do
      pause = %{"op" => "pause", "session" => "g5", "topic" => @t, "cmd_id" => "a1"}
      resume = %{"op" => "resume", "session" => "g5", "topic" => @t, "cmd_id" => "a2", "wait" => false}
      t1 = Task.async(fn -> Gate.handle(pause, &direct/1, store: s, wait_ms: 5_000) end)
      TestWait.until(fn -> match?(%{data: %{"cmd_id" => "a1"}}, Store.get(s, "session_run", "g5", "wanted")) end)
      t2 = Task.async(fn -> Gate.handle(resume, &direct/1, store: s, wait_ms: 5_000) end)
      # the second waits its turn: it does not replace the first before it ran
      runner(s, SessionRun, ["session_run"], FakeRun)
      r1 = Task.await(t1, 10_000)
      r2 = Task.await(t2, 10_000)
      assert r1["accepted"] == true and r1["op"] == "pause" and r1["cmd_id"] == "a1"
      assert r2["accepted"] == true and r2["op"] == "resume" and r2["cmd_id"] == "a2"
      assert World.calls({:apply, "g5", "pause"}) == 1 and World.calls({:apply, "g5", "resume"}) == 1
      assert Store.get(s, "session_run", "g5", "wanted").data["prev"]["cmd_id"] == "a1"
    end

    test "a command not started by the next one's turn is superseded, and its caller is told", %{store: s} do
      pause = %{"op" => "pause", "session" => "g6", "topic" => @t, "cmd_id" => "b1"}
      kill = %{"op" => "kill", "session" => "g6", "topic" => @t, "cmd_id" => "b2"}
      t1 = Task.async(fn -> Gate.handle(pause, &direct/1, store: s, wait_ms: 5_000) end)
      TestWait.until(fn -> match?(%{data: %{"cmd_id" => "b1"}}, Store.get(s, "session_run", "g6", "wanted")) end)
      t2 = Task.async(fn -> Gate.handle(kill, &direct/1, store: s, wait_ms: 5_000, turn_ms: 200) end)
      TestWait.until(fn -> match?(%{data: %{"cmd_id" => "b2"}}, Store.get(s, "session_run", "g6", "wanted")) end)
      runner(s, SessionRun, ["session_run"], FakeRun)
      r1 = Task.await(t1, 10_000)
      assert r1["accepted"] == false and r1["superseded"] == true and r1["error"] =~ "replaced cmd b1 before it ran"
      assert Task.await(t2, 10_000)["op"] == "kill"
      assert World.calls({:apply, "g6", "pause"}) == 0 and World.calls({:apply, "g6", "kill"}) == 1
    end

    test "a command while the session is still applying the last one is refused busy", %{store: s} do
      World.put({:hold, "pause"}, self())
      runner(s, SessionRun, ["session_run"], FakeRun)
      pause = %{"op" => "pause", "session" => "g7", "topic" => @t, "cmd_id" => "d1"}
      t1 = Task.async(fn -> Gate.handle(pause, &direct/1, store: s, wait_ms: 5_000) end)
      assert_receive {:applying, "pause", pid}, 5_000
      kill = %{"op" => "kill", "session" => "g7", "topic" => @t, "cmd_id" => "d2"}
      r2 = Gate.handle(kill, &direct/1, store: s, turn_ms: 200)
      assert r2["accepted"] == false and r2["busy"] == true and r2["error"] =~ "still applying cmd d1"
      send(pid, :go)
      assert Task.await(t1, 10_000)["accepted"] == true
      assert World.calls({:apply, "g7", "kill"}) == 0
    end
  end

  describe "edge stop and lane A's daemon" do
    defmodule UntrackedDaemon do
      @moduledoc "Lane A's daemon for a session it never started: `:ok` without calling `stop` (rec-a daemon.ex:57)."
      def running?(_sid), do: false
      def stop_session(_sid, _why, _opts), do: :ok
    end

    defmodule TrackedDaemon do
      @moduledoc "Lane A's daemon for a session it runs: refuses when `busy?` says a tool runs."
      def running?(_sid), do: true

      def stop_session(_sid, _why, opts) do
        cond do
          opts[:busy?].() -> {:error, :busy}
          match?({:ok, _}, opts[:stop].()) -> :ok
          true -> {:error, {:failed, "stop"}}
        end
      end
    end

    test "a session the daemon does not track is stopped by the command itself" do
      me = self()

      stop = fn ->
        send(me, :stopped)
        {:ok, %{"paused" => true}}
      end

      assert {:ok, %{"paused" => true}} = Edge.stop("s1", "paused", stop, daemon: UntrackedDaemon)
      assert_received :stopped
    end

    test "a tracked session goes through the daemon with the busy check (NoKillMidTool)" do
      me = self()
      # the daemon is a named process: a loaded module with no process is a topic node (no daemon)
      start_supervised!(named(TrackedDaemon))

      stop = fn ->
        send(me, :stopped)
        {:ok, %{}}
      end

      assert {:error, :busy} = Edge.stop("s1", "paused", stop, daemon: TrackedDaemon, busy?: fn -> true end)
      refute_received :stopped
      assert {:ok, %{}} = Edge.stop("s1", "paused", stop, daemon: TrackedDaemon, busy?: fn -> false end)
      assert_received :stopped
    end

    defmodule StartDaemon do
      @moduledoc "Lane A's daemon start guard: runs `start` when the lease holds."
      def start_session(_sid, opts), do: if(opts[:lease?].(), do: ok(opts[:start].()), else: {:error, :no_lease})
      def running?(_sid), do: raise("not on a topic node")
      def stop_session(_sid, _why, _opts), do: raise("not on a topic node")
      defp ok({:ok, _}), do: :ok
      defp ok(other), do: other
    end

    test "a topic node runs no daemon: start and stop go straight to the command (no noproc)" do
      me = self()
      start = fn -> reply(me, :started, {:ok, %{"started" => true}}) end
      stop = fn -> reply(me, :stopped, {:ok, %{"paused" => true}}) end

      # the real daemon module is loaded in this build but its process is not running here
      assert Code.ensure_loaded?(Polianka.Machine.Daemon) and Process.whereis(Polianka.Machine.Daemon) == nil
      assert {:ok, %{"started" => true}} = Edge.start("s2", start, fn -> true end)
      assert_received :started
      assert {:ok, %{"paused" => true}} = Edge.stop("s2", "paused", stop, busy?: fn -> false end)
      assert_received :stopped
    end

    test "a loaded daemon module with no process is skipped" do
      me = self()
      start = fn -> reply(me, :started, {:ok, %{"started" => true}}) end
      stop = fn -> reply(me, :stopped, {:ok, %{"paused" => true}}) end

      assert {:ok, %{"started" => true}} = Edge.start("s1", start, fn -> false end, daemon: StartDaemon)
      assert_received :started
      assert {:ok, %{"paused" => true}} = Edge.stop("s1", "paused", stop, daemon: StartDaemon)
      assert_received :stopped
    end

    defp reply(pid, msg, r) do
      send(pid, msg)
      r
    end

    defp named(mod), do: %{id: mod, start: {Agent, :start_link, [fn -> nil end, [name: mod]]}}

    test "a running daemon guards the start with its lease check" do
      me = self()
      start_supervised!(named(StartDaemon))
      start = fn -> reply(me, :started, {:ok, %{}}) end

      assert {:error, ":no_lease"} = Edge.start("s1", start, fn -> false end, daemon: StartDaemon)
      refute_received :started
      assert {:ok, %{}} = Edge.start("s1", start, fn -> true end, daemon: StartDaemon)
      assert_received :started
    end
  end
end
