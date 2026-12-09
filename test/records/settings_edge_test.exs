Code.require_file("../session/support/fake_harness.exs", __DIR__)

defmodule Polianka.Records.SettingsEdgeTest do
  # lane B on a real topic edge (Polianka.Edge.Runtime + TopicEdge, the real command, rpc, connect and hold paths),
  # a scripted jcode harness behind the session module, the records store and the settings runner.
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Records.{Monitors, ReconcilerKit, Settings, Store}
  alias Polianka.Records.Monitors.Log
  alias Polianka.Session.Server
  alias Polianka.Test.FakeHarness

  @kind "session_settings"

  import Polianka.Test.SettingsEdge,
    only: [runner: 1, row: 0, status!: 1, status!: 3, pick: 2, pick: 3, wait_until: 1]

  alias Polianka.Test.SettingsEdge.Harness

  setup do
    # the gate table is node-wide and outlives a test: a gate an earlier test left on "s1" at a higher version
    # would keep this test's lift from ever reaching its pick version, so clear it first
    Settings.ungate("s1", :all)
    Polianka.Test.SettingsEdge.start()
  end

  defp seen_at(store, v), do: ReconcilerKit.await_seen(store, @kind, "s1", v)

  # the order of harness model sets and the hold release, as the session sees them
  defp order(ref, acc \\ []) do
    receive do
      {:sent, %{req: "set_model", model: m}} -> order(ref, [{:set_model, m} | acc])
      {:model_hold_done, ^ref} -> Enum.reverse([:released | acc])
    after
      3_000 -> Enum.reverse([:timeout | acc])
    end
  end

  # a real Polianka.Session.Server for `id` on a scripted jcode (its delivery holds on the pick gate)
  defp session_server(id) do
    base = Path.join(System.tmp_dir!(), "pe-recb-srv-#{System.unique_integer([:positive])}")
    run = Path.join(base, "run")
    File.mkdir_p!(Path.join(base, "home"))
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Polianka.Jcode.Daemon.paths(run).api, [])

    on_exit(fn ->
      Polianka.Session.Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, _} =
      Polianka.Session.Supervisor.start(id: id, home: Path.join(base, "home"), run: run, cwd: base, policy: %{})

    wait_until(fn -> Server.info(id).status == :idle end)
    {h, base}
  end

  # the session's connect check is done (no connect model hold): a held prompt then waits on the pick gate only
  defp connected!(id), do: wait_until(fn -> Map.get(elem(:sys.get_state(Server.via(id)), 1), :model_hold) == nil end)

  defp sends(h), do: for(%{"req" => "send_message"} = f <- FakeHarness.frames(h), do: f)

  defp topic_watches(topic, on?),
    do: %{"op" => "topic_watches", "args" => %{"topic" => topic, "paused" => on?, "why" => "topic_archived"}}

  # stands in for the topic's watch hub: forwards its casts to the test as {hub, msg}
  defp fake_watch_hub(topic) do
    me = self()

    pid =
      spawn_link(fn ->
        Process.register(self(), Polianka.Edge.Runtime.Hosts.watches_name(topic))
        send(me, :registered)

        fwd = fn f ->
          receive do
            {:"$gen_cast", m} ->
              send(me, {self(), m})
              f.(f)
          end
        end

        fwd.(fwd)
      end)

    assert_receive :registered
    pid
  end

  describe "picks go through the record, every pick path" do
    setup %{store: store} do
      runner(store)
      status!("live")
      :ok
    end

    test "op set_model on a live session: wanted from the command, applied to the harness, seen from the read-back",
         %{rt: rt, store: store} do
      reply = pick(rt, "claude-opus-4-7")
      assert %{"accepted" => true, "record_version" => v, "applies" => "now"} = reply
      w = Store.get(store, @kind, "s1", "wanted")
      assert %{version: ^v, writer: "lili", reason: "set_model"} = w
      assert w.data["model"] =~ "claude-opus-4-7"
      assert is_integer(w.data["picked_at"])

      s = seen_at(store, v)
      assert s.state == "ok" and s.reason == "applied to the harness"
      assert s.data["model"] =~ "claude-opus-4-7"
      assert_received {:sent, %{req: "set_model", model: "claude:claude-opus-4-7"}}
      assert Harness.state().model == "claude-opus-4-7"
      assert row()["model"] =~ "claude-opus-4-7"
    end

    test "rpc set_model (the sync rpc path) records the pick the same way", %{rt: rt, store: store} do
      assert %{"accepted" => true, "record_version" => v} = pick(rt, "claude-opus-4-7", :rpc)
      assert seen_at(store, v).state == "ok"
      assert Harness.state().model == "claude-opus-4-7"
    end

    test "op rpc with an inner set_thinking_level records thinking", %{rt: rt, store: store} do
      c = %{"op" => "rpc", "session" => "s1", "rpc" => %{"type" => "set_thinking_level", "level" => "medium"}}
      assert %{"accepted" => true, "record_version" => v} = Runtime.handle(rt, c)
      assert Store.get(store, @kind, "s1", "wanted").data["thinking"] == "medium"
      assert seen_at(store, v).state == "ok"
      assert Harness.state().effort == "medium"
    end

    test "a harness that refuses: seen is an error with what it runs, not ok", %{rt: rt, store: store} do
      Harness.put(refuse: true)
      %{"record_version" => v} = pick(rt, "claude-opus-4-7")
      s = seen_at(store, v)
      assert s.state == "error"
      assert s.data["model"] =~ "haiku"
      assert s.reason =~ "harness runs"
    end

    test "a live pick gates delivery until the harness runs it: no prompt goes out on the old model",
         %{rt: rt, store: store} do
      Harness.put(refuse: true)
      %{"record_version" => v} = pick(rt, "claude-opus-4-7")
      # the pick reply is back and the harness still runs haiku: the session holds its prompts
      assert Settings.gated?("s1")
      assert seen_at(store, v).state == "error"
      Process.sleep(200)
      assert Settings.gated?("s1")
      assert Harness.state().model =~ "haiku"

      Harness.put(refuse: false)
      assert wait_until(fn -> not Settings.gated?("s1") end)
      assert Harness.state().model == "claude-opus-4-7"
      assert seen_at(store, v).state == "ok"
    end

    test "pick then prompt at once on the real session server: the turn runs on the picked model",
         %{rt: rt, store: store} do
      {h, base} = session_server("s1")
      Log.open(nil, 86_400_000)
      Log.clear()
      # the harness takes the model only when the test says so: the prompt must wait that long
      Harness.put(refuse: true)
      %{"record_version" => v} = pick(rt, "claude-opus-4-7")
      :ok = Server.send_message("s1", "right after the pick")
      Process.sleep(250)
      assert sends(h) == []
      assert Settings.gated?("s1")
      refute Harness.state().model == "claude-opus-4-7"

      Harness.put(refuse: false)
      wait_until(fn -> sends(h) != [] end)
      # the gate lifts only after the harness read-back names the pick: the turn went out on it
      assert [%{"content" => "right after the pick"}] = sends(h)
      assert Harness.state().model == "claude-opus-4-7"
      assert seen_at(store, v).state == "ok"
      refute Settings.gated?("s1")
      # lane I's monitors: no record check and no NoWrongModelTurn breach
      Monitors.assert_zero(store)
      assert Log.counts(86_400_000)["NoWrongModelTurn"] == nil
      File.rm_rf(base)
    end

    test "a pick the harness keeps refusing: the held prompt fails as not sent after pick_hold_ms, with the reason",
         %{rt: rt} do
      prev = Application.fetch_env(:polianka, :pick_hold_ms)
      # the session server runs under the app supervisor: a process-local Config.put_test would not reach it
      Application.put_env(:polianka, :pick_hold_ms, 400)

      on_exit(fn ->
        case prev do
          {:ok, v} -> Application.put_env(:polianka, :pick_hold_ms, v)
          :error -> Application.delete_env(:polianka, :pick_hold_ms)
        end
      end)

      {h, base} = session_server("s1")
      connected!("s1")
      Harness.put(refuse: true)
      %{"record_version" => _} = pick(rt, "claude-opus-4-7")
      :ok = Server.send_message("s1", "held on a refused pick")
      Process.sleep(150)
      assert Server.info("s1").follow_ups == 1

      # the hold ran out: the prompt is dropped, never sent on the old model, and the row says why
      assert wait_until(fn -> Server.info("s1").follow_ups == 0 end)
      assert sends(h) == []
      {_st, d} = :sys.get_state(Server.via("s1"))
      assert {_, "not sent: model or effort pick not confirmed in 400 ms"} = d.last_status
      # the gate stays (the reconciler still retries the pick): delivery opens when the harness takes it
      assert Settings.gated?("s1")
      Harness.put(refuse: false)
      assert wait_until(fn -> not Settings.gated?("s1") end)
      :ok = Server.send_message("s1", "after the pick took")
      assert wait_until(fn -> sends(h) != [] end)
      assert [%{"content" => "after the pick took"}] = sends(h)
      File.rm_rf(base)
    end

    test "two refused picks: each held prompt still fails pick_hold_ms after it was held, a newer pick does not reset it",
         %{rt: rt} do
      prev = Application.fetch_env(:polianka, :pick_hold_ms)
      Application.put_env(:polianka, :pick_hold_ms, 400)

      on_exit(fn ->
        case prev do
          {:ok, v} -> Application.put_env(:polianka, :pick_hold_ms, v)
          :error -> Application.delete_env(:polianka, :pick_hold_ms)
        end
      end)

      {h, base} = session_server("s1")
      connected!("s1")
      Harness.put(refuse: true)
      %{"record_version" => _} = pick(rt, "claude-opus-4-7")
      t0 = System.monotonic_time(:millisecond)
      :ok = Server.send_message("s1", "held on the first pick")
      Process.sleep(200)

      # a re-pick before the first prompt's deadline (an effort pick), refused as well, and a second prompt held behind it
      c = %{"op" => "rpc", "session" => "s1", "rpc" => %{"type" => "set_thinking_level", "level" => "medium"}}
      assert %{"record_version" => _} = Runtime.handle(rt, c)
      :ok = Server.send_message("s1", "held on the second pick")
      assert wait_until(fn -> Server.info("s1").follow_ups == 2 end)

      # the first prompt goes at its own deadline, the second one stays until its own
      assert wait_until(fn -> Server.info("s1").follow_ups == 1 end)
      first = System.monotonic_time(:millisecond) - t0
      assert first >= 400 and first < 600
      assert wait_until(fn -> Server.info("s1").follow_ups == 0 end)
      second = System.monotonic_time(:millisecond) - t0
      assert second >= 600
      assert sends(h) == []
      {_st, d} = :sys.get_state(Server.via("s1"))
      assert {_, "not sent: model or effort pick not confirmed in 400 ms"} = d.last_status
      assert d.pick_held == %{}
      # the harness takes the picks: the gate lifts and nothing pending is left for the next test
      Harness.put(refuse: false)
      assert wait_until(fn -> not Settings.gated?("s1") end)
      File.rm_rf(base)
    end

    test "a session that is not running: the row takes the pick for the next start", %{rt: rt, store: store} do
      status!("stopped")
      %{"record_version" => v, "applies" => "next_start"} = pick(rt, "claude-opus-4-7")
      s = seen_at(store, v)
      assert s.state == "ok" and s.data["applies"] == "next_start"
      assert row()["model"] =~ "claude-opus-4-7"
      refute_received {:sent, %{req: "set_model", model: "claude:claude-opus-4-7"}}
    end
  end

  describe "issue row 6: no turn on a model that was not asked for" do
    # the real connect path: HostDeps.connected -> the edge -> Models.on_connected; the session's prompts wait for
    # {:model_hold_done, ref}. The harness came back on haiku; the pick is opus.

    test "a connect of a starting session holds until the harness runs the pick and seen names this connect",
         %{rt: rt, store: store} do
      runner(store)
      status!("live")
      %{"record_version" => v} = pick(rt, "claude-opus-4-7")
      seen_at(store, v)
      Harness.put(model: "claude-haiku-5-5")
      flush_sent()
      HostDeps.adopt("s1", %{"status" => "starting"})
      wait_until(fn -> row()["status"] == "starting" end)
      ref = HostDeps.connected("s1", :launched)
      assert order(ref) == [{:set_model, "claude:claude-opus-4-7"}, :released]
      pair = Store.pair(store, @kind, "s1")
      assert Store.caught_up?(pair) and pair.seen.state == "ok" and pair.seen.data["epoch"] == inspect(ref)
    end

    test "a refusing harness keeps the prompts held (no wrong-model turn), the hold timer keeps it",
         %{rt: rt, store: store} do
      runner(store)
      status!("live")
      %{"record_version" => v} = pick(rt, "claude-opus-4-7")
      seen_at(store, v)
      Harness.put(model: "claude-haiku-5-5", refuse: true)
      ref = HostDeps.connected("s1", :reused)
      refute_receive {:model_hold_done, ^ref}, 1_000
      assert Settings.keep_hold?("s1", ref)
      assert Store.get(store, @kind, "s1", "seen").state == "error"

      # the harness takes it on a later pass: released then
      Harness.put(refuse: false)
      send(Settings.runner(), {:enqueue, {@kind, "s1"}})
      assert_receive {:model_hold_done, ^ref}, 5_000
      assert Harness.state().model == "claude-opus-4-7"
    end

    # VERSIONED_SEEN (recs.qnt gate L127, appear L260 resets cfgSeen): no turn before seen names this connect, also
    # with the runner down; the held prompts are bounded by the pick hold
    test "the runner gone: the connect still holds, and its held prompts get the pick hold deadline",
         %{rt: rt, store: store} do
      prev = Application.fetch_env(:polianka, :pick_hold_ms)
      Application.put_env(:polianka, :pick_hold_ms, 300)

      on_exit(fn ->
        case prev do
          {:ok, v} -> Application.put_env(:polianka, :pick_hold_ms, v)
          :error -> Application.delete_env(:polianka, :pick_hold_ms)
        end
      end)

      runner(store)
      status!("live")
      %{"record_version" => v} = pick(rt, "claude-opus-4-7")
      seen_at(store, v)
      Harness.put(model: "claude-haiku-5-5", refuse: true)
      ref = HostDeps.connected("s1", :reused)
      refute_receive {:model_hold_done, ^ref}, 500

      Process.unregister(Settings.runner())
      assert Settings.keep_hold?("s1", ref)
      assert Settings.connect_held?("s1", ref)
      refute Settings.connect_held?("s1", make_ref())

      d = %{id: "s1", model_hold: ref, follow_ups: :queue.from_list(["held"])}
      assert %{pick_held: %{"held" => _}} = Polianka.Records.PickHold.arm(d)
      assert_receive :pick_hold_check, 2_000
    end

    test "a session with no record is backfilled from its row at connect", %{store: store} do
      runner(store)
      status!("live", "anthropic/claude-opus-4-7", "low")
      ref = HostDeps.connected("s1", :reused)
      assert_receive {:model_hold_done, ^ref}, 5_000
      assert %{version: 1, writer: "hub", reason: "backfill"} = Store.get(store, @kind, "s1", "wanted")
      assert Harness.state().model == "claude-opus-4-7"
    end
  end

  describe "topic settings" do
    test "the op is recorded, watches_paused is applied by the runner", %{rt: rt, store: store} do
      runner(store)

      reply =
        Runtime.handle(rt, %{
          "op" => "topic_settings",
          "topic" => "t1",
          "args" => %{"patch" => %{"auto_relaunch" => false}}
        })

      assert %{"accepted" => true} = reply
      assert %{data: %{"auto_relaunch" => false}} = Store.get(store, "topic_settings", "t1", "wanted")

      {:ok, w} = Settings.pause_watches("t1", "hub", true)
      s = ReconcilerKit.await_seen(store, "topic_settings", "t1", w.version)
      assert s.state == "ok" and s.data["watches_paused"] == true

      {:ok, ts} = Settings.in_edge("t1", fn st -> {st.topic_settings["t1"], st} end)
      assert ts["watches_paused"] == true and ts["auto_relaunch"] == false
    end

    # shared-edits J: archive records watches_paused and the runner pauses the hub
    test "topic_watches writes watches_paused, the runner pauses and resumes the watch hub",
         %{rt: rt, store: store} do
      runner(store)
      hub = fake_watch_hub("t1")

      reply = Runtime.handle(rt, topic_watches("t1", true))
      assert %{"paused" => true, "recorded" => true} = reply
      assert %{data: %{"watches_paused" => true}} = Store.get(store, "topic_settings", "t1", "wanted")
      assert_receive {^hub, {:topic_pause, true, "topic_archived"}}, 5_000

      assert %{"paused" => false, "recorded" => true} = Runtime.handle(rt, topic_watches("t1", false))
      assert_receive {^hub, {:topic_pause, false, "topic_archived"}}, 5_000
      # owner_resumed from attaching s1 is expected here, only a second pause would be wrong
      refute_receive {^hub, {:topic_pause, _, _}}, 300
    end
  end

  defp flush_sent do
    receive do
      {:sent, _} -> flush_sent()
      {:call, _, _} -> flush_sent()
    after
      0 -> :ok
    end
  end
end
