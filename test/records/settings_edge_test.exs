Code.require_file("../session/support/fake_harness.exs", __DIR__)

defmodule Polianka.Records.SettingsEdgeTest do
  # lane B on a real topic edge (Polianka.Edge.Runtime + TopicEdge, the real command, rpc, connect and hold paths),
  # a scripted jcode harness behind the session module, the records store and the settings runner.
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Records.{Monitors, ReconcilerKit, Settings, Shadow, Store}
  alias Polianka.Records.Monitors.Log
  alias Polianka.Session.Server
  alias Polianka.Test.FakeHarness

  @kind "session_settings"

  import Polianka.Test.SettingsEdge,
    only: [runner: 1, mode!: 2, mode!: 3, row: 0, status!: 1, status!: 3, pick: 2, pick: 3, wait_until: 1]

  alias Polianka.Test.SettingsEdge.Harness

  setup do
    ctx = Polianka.Test.SettingsEdge.start()
    Shadow.reset(@kind, "t1")
    ctx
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

  describe "picks in new mode go through the record, every pick path" do
    setup %{store: store} do
      mode!(store, "new")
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

    test "old path: a connect of a starting session releases before the pick is set (the wrong-model window)",
         %{rt: rt} do
      status!("live")
      pick(rt, "claude-opus-4-7")
      Harness.put(model: "claude-haiku-5-5")
      flush_sent()
      HostDeps.adopt("s1", %{"status" => "starting"})
      wait_until(fn -> row()["status"] == "starting" end)
      ref = HostDeps.connected("s1", :launched)
      assert hd(order(ref)) == :released
    end

    test "new mode: the same connect holds until the harness runs the pick and seen names this connect",
         %{rt: rt, store: store} do
      mode!(store, "new")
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

    test "new mode: a refusing harness keeps the prompts held (no wrong-model turn), the hold timer keeps it",
         %{rt: rt, store: store} do
      mode!(store, "new")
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

    test "new mode: a session with no record is backfilled from its row at connect", %{store: store} do
      mode!(store, "new")
      runner(store)
      status!("live", "anthropic/claude-opus-4-7", "low")
      ref = HostDeps.connected("s1", :reused)
      assert_receive {:model_hold_done, ^ref}, 5_000
      assert %{version: 1, writer: "hub", reason: "backfill"} = Store.get(store, @kind, "s1", "wanted")
      assert Harness.state().model == "claude-opus-4-7"
    end
  end

  describe "flips" do
    test "old -> shadow -> new -> old -> new keeps every pick", %{rt: rt, store: store} do
      runner(store)
      status!("live")

      # old: jcode takes it, its change report writes the row, no record
      assert %{"accepted" => true} = old_pick(rt, "claude-opus-4-7")
      assert Store.get(store, @kind, "s1", "wanted") == nil

      # shadow: still the old path, compared, no record
      mode!(store, "shadow")
      old_pick(rt, "claude-sonnet-5-5")
      # a live pick runs as a sync rpc in the caller (not through Commands.run): nothing to compare, nothing differs
      assert %{differ: 0} = Shadow.report(@kind, "t1")
      assert Store.get(store, @kind, "s1", "wanted") == nil

      # new: the connect backfills the old path's pick, a later pick is a version
      mode!(store, "new")
      ref = HostDeps.connected("s1", :reused)
      assert_receive {:model_hold_done, ^ref}, 5_000
      assert Store.get(store, @kind, "s1", "wanted").data["model"] =~ "claude-sonnet-5-5"
      %{"record_version" => v} = pick(rt, "claude-haiku-5-5")
      assert seen_at(store, v).state == "ok"
      assert Harness.state().model == "claude-haiku-5-5"

      # old again: the old path picks; a pass hands nothing stale back over it
      mode!(store, "old")
      assert %{"accepted" => true} = old_pick(rt, "claude-opus-4-7")
      assert Store.get(store, @kind, "s1", "wanted").version == v
      send(Settings.runner(), {:enqueue, {@kind, "s1"}})
      Process.sleep(200)
      assert row()["model"] =~ "claude-opus-4-7"

      # new again: the old path's pick is the next version (resync), not the stale record
      mode!(store, "new")
      HostDeps.adopt("s1", %{"status" => "live"})
      Harness.put(model: "claude-haiku-5-5")
      ref = HostDeps.connected("s1", :reused)
      assert_receive {:model_hold_done, ^ref}, 5_000
      assert Harness.state().model == "claude-opus-4-7"
    end

    test "switch back to old while a connect is held hands it to the old check, the open record goes back to the row",
         %{rt: rt, store: store} do
      mode!(store, "new")
      runner(store)
      status!("live")
      Harness.put(refuse: true)
      %{"record_version" => v} = pick(rt, "claude-opus-4-7")
      assert seen_at(store, v).state == "error"
      ref = HostDeps.connected("s1", :reused)
      refute_receive {:model_hold_done, ^ref}, 500

      # rollback through the real switch
      mode!(store, "old")
      Harness.put(refuse: false)
      send(Settings.runner(), {:enqueue, {@kind, "s1"}})

      # the old check (reassert from the row) runs and releases
      assert_receive {:model_hold_done, ^ref}, 5_000
      assert Store.get(store, @kind, "s1", "seen").reason == "handed back to the old path"
      assert row()["model"] =~ "claude-opus-4-7"
      assert Settings.live("s1") == nil
    end
  end

  describe "topic settings" do
    test "new mode: the op is recorded, watches_paused is applied by the runner", %{rt: rt, store: store} do
      mode!(store, "new", "topic_settings")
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

    # shared-edits J: with watch and topic_settings new, archive records watches_paused and the runner pauses the hub
    test "new mode: topic_watches writes watches_paused, the runner pauses and resumes the watch hub",
         %{rt: rt, store: store} do
      mode!(store, "new", "topic_settings")
      mode!(store, "new", "watch")
      runner(store)
      hub = fake_watch_hub("t1")

      reply = Runtime.handle(rt, topic_watches("t1", true))
      assert %{"paused" => true, "recorded" => true} = reply
      assert %{data: %{"watches_paused" => true}} = Store.get(store, "topic_settings", "t1", "wanted")
      assert_receive {^hub, {:topic_pause, true, "topic_archived"}}, 5_000

      assert %{"paused" => false, "recorded" => true} = Runtime.handle(rt, topic_watches("t1", false))
      assert_receive {^hub, {:topic_pause, false, "topic_archived"}}, 5_000
      refute_receive {^hub, _}, 300
    end

    test "watch old: topic_watches pauses the hub directly and writes no record", %{rt: rt, store: store} do
      mode!(store, "new", "topic_settings")
      runner(store)
      hub = fake_watch_hub("t1")

      reply = Runtime.handle(rt, topic_watches("t1", true))
      assert reply["paused"] == true and reply["recorded"] == nil
      assert_receive {^hub, {:topic_pause, true, "topic_archived"}}, 5_000
      assert Store.get(store, "topic_settings", "t1", "wanted") == nil
    end
  end

  # an old-path pick to a live session: the row takes jcode's model from its change report (pe_model), which the
  # fake harness does not send, so the test writes that report
  defp old_pick(rt, model) do
    reply = pick(rt, model)
    wait_until(fn -> Harness.state().model == model end)
    HostDeps.adopt("s1", %{"model" => "anthropic/" <> model})
    wait_until(fn -> row()["model"] =~ model end)
    reply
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
