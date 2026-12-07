defmodule Polianka.Records.RequestsTest do
  # one named fake world per test: not async
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Record, Requests, Runner, Store, Switch}
  alias Polianka.Records.Requests.{Adhoc, Edge, Handoff, Land, Prune, SessionRun, Spawn}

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

  defmodule FakeRun do
    @moduledoc false
    alias Polianka.Records.RequestsTest.World
    def status(sid), do: World.get({:run, sid}, "stopped")
    def start(sid, _d), do: World.call({:start, sid}) && World.put({:run, sid}, "running") && :ok

    def stop(sid, why) do
      World.call({:stop, sid})
      if World.get(:noop_stop), do: :ok, else: stop!(sid, why)
    end

    defp stop!(sid, why) do
      World.put({:run, sid}, if(why == "ended", do: "stopped", else: why))
      :ok
    end
  end

  setup do
    World.start()
    store = start_store(:event_store)
    %{store: store}
  end

  defp runner(store, mod, kinds, fx, extra \\ []),
    do: start_runner(store, [reconciler: mod, kinds: kinds, state: %{store: store, fx: fx}] ++ extra)

  defp new!(store, kind), do: {:ok, _} = Switch.set(store, "lili", kind, @t, "new")

  describe "land (issue 5)" do
    test "runs the step machine once, records the result and wakes the manager", %{store: s} do
      new!(s, "land")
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
      new!(s, "land")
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
        new!(s, "land")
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
      new!(s, "land")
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

    test "old mode: the record waits, nothing acts", %{store: s} do
      runner(s, Land, ["land"], FakeLand)
      Land.submit(s, "session:s1", @t, "L4", %{"name" => "d", "repo" => "r"})
      Process.sleep(300)
      assert Store.get(s, "land", "L4", "request").state == "new"
      assert World.calls({:check, "d"}) == 0
    end
  end

  describe "adhoc (issue 11)" do
    setup %{store: s} do
      new!(s, "adhoc")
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
      new!(s, "spawn")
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
      new!(s, "spawn")
      runner(s, Spawn, ["spawn"], FakeSpawn)
      Spawn.submit(s, "manager:m1", @t, "s8")
      assert await_request_state(s, "spawn", "s8", "done").reason == "already live"
      assert World.calls({:start, "s8"}) == 0
    end

    test "handoff after_task waits while busy; never is done at once", %{store: s} do
      World.put(:busy, true)
      new!(s, "handoff")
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
      new!(s, "prune")
      runner(s, Prune, ["prune"], FakeSpawn)
      {:ok, _} = Prune.submit(s, "session:s1", @t, "w1", %{})
      assert await_request_state(s, "prune", Prune.id(@t, "w1"), "done").reason == "already removed"
    end
  end

  describe "switch per kind: old waits, flip acts, rollback hands back (c13)" do
    @kinds [
      {"land", Land, ["land"], FakeLand},
      {"prune", Prune, ["prune"], FakeSpawn},
      {"spawn", Spawn, ["spawn"], FakeSpawn},
      {"handoff", Handoff, ["handoff"], FakeSpawn},
      {"adhoc", Adhoc, ["adhoc"], FakeAdhoc}
    ]

    defp ask!(s, "land", n), do: ok_id(Land.submit(s, "session:s1", @t, n, %{"name" => n, "repo" => "r"}))
    defp ask!(s, "prune", n), do: ok_id(Prune.submit(s, "session:s1", @t, n, %{}))
    defp ask!(s, "spawn", n), do: ok_id(Spawn.submit(s, "manager:m1", @t, n))
    defp ask!(s, "handoff", n), do: ok_id(Handoff.submit(s, "session:s1", @t, n, %{"when" => "never"}))
    defp ask!(s, "adhoc", n), do: ok_id(Adhoc.submit(s, "lili", @t, n, %{"action" => "push"}))

    defp ok_id({:ok, r}), do: r.id

    defp rollback(on) do
      if on,
        do: Application.put_env(:polianka, :records_rollback, true),
        else: Application.delete_env(:polianka, :records_rollback)
    end

    for {kind, mod, kinds, fx} <- @kinds do
      test "#{kind}", %{store: s} do
        on_exit(fn -> rollback(false) end)
        World.put(:live, ["a", "b"])
        World.put(:removed, ["a", "b"])
        kind = unquote(kind)
        %{runner: run} = runner(s, unquote(mod), unquote(kinds), unquote(fx))

        a = ask!(s, kind, "a")
        Process.sleep(200)
        assert Requests.get(s, kind, a).state == "new"

        new!(s, kind)
        Runner.sweep(run)
        assert await_request_state(s, kind, a, "done")

        rollback(true)
        assert Requests.mode(s, kind, @t) == "old"
        b = ask!(s, kind, "b")
        Runner.sweep(run)
        Process.sleep(200)
        # nothing acts on b; it is an open request the old path takes back
        assert Requests.get(s, kind, b).state == "new"
        assert [^b] = for(r <- Requests.open(s, kinds: [kind]), do: r.id)

        rollback(false)
        Runner.sweep(run)
        assert await_request_state(s, kind, b, "done")
        assert Requests.get(s, kind, a).state == "done"
      end
    end

    test "hints dropped: the poll still finishes the land", %{store: s} do
      new!(s, "land")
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
    test "old mode writes no seen; new mode starts and stops", %{store: s} do
      %{runner: run} = runner(s, SessionRun, ["session_run"], FakeRun)
      {:ok, w} = SessionRun.want(s, "manager:m1", @t, "s1", "running")
      Process.sleep(300)
      assert Store.get(s, "session_run", "s1", "seen") == nil
      assert World.calls({:start, "s1"}) == 0

      new!(s, "session_run")
      Runner.sweep(run)
      seen = await_seen(s, "session_run", "s1", w.version)
      assert seen.state == "ok" and seen.data["run"] == "running"

      {:ok, w2} = SessionRun.want(s, "manager:m1", @t, "s1", "paused")
      assert await_seen(s, "session_run", "s1", w2.version).data["run"] == "paused"
      assert World.calls({:start, "s1"}) == 1 and World.calls({:stop, "s1"}) == 1

      {:ok, _} = Store.finish(s, "manager:m1", "session_run", "s1", "killed")
      assert await_seen(s, "session_run", "s1", w2.version + 1).state == "gone"
    end

    test "a stop that returns ok but leaves the session running is not seen as paused", %{store: s} do
      World.put({:run, "s2"}, "running")
      World.put(:noop_stop, true)
      new!(s, "session_run")
      runner(s, SessionRun, ["session_run"], FakeRun)
      {:ok, w} = SessionRun.want(s, "manager:m1", @t, "s2", "paused")
      seen = await_seen(s, "session_run", "s2", w.version)
      assert seen.state != "ok" and seen.data["run"] != "paused"
      assert seen.reason =~ "session is running after the act"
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

      assert {:error, ":busy"} = Edge.stop("s1", "paused", stop, daemon: TrackedDaemon, busy?: fn -> true end)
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
