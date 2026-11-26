defmodule Polianka.Root.WakeTest do
  use ExUnit.Case, async: false
  alias Polianka.Root.Server
  alias Polianka.Wake.{AutoResume, Items}

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    dir = Path.join(System.tmp_dir!(), "root-wake-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp deliver_to(pid),
    do: fn sid, text, how ->
      send(pid, {:delivered, sid, text, how})
      :ok
    end

  defp start(dir, extra) do
    {:ok, pid} =
      Server.start_link(
        Keyword.merge([topic: "t", root_sid: "mgr", dir: dir, sweep_ms: 3_600_000, deliver: deliver_to(self())], extra)
      )

    Process.unlink(pid)
    pid
  end

  defp saved(dir) do
    if pid = Server.whereis("t"), do: Server.persist(pid)
    Polianka.Persist.get(:root_state, Path.join(dir, "root.json"))
  end

  describe "AutoResume (errors.ts)" do
    @net %{cls: "network", label: "network", retryable: true}
    test "backoff 60/120/300/600, notify after 3, give up after max" do
      {plans, _} =
        Enum.map_reduce(1..9, %{}, fn i, st -> AutoResume.failed(st, "c", @net, i * 1000) end)

      assert Enum.map(plans, & &1["in_s"]) == [60, 120, 300, 600, 600, 600, 600, 600, nil]
      assert Enum.map(plans, & &1["notify"]) == [false, false, false, true, true, true, true, true, true]
      assert List.last(plans)["auto_retrying"] == false
      assert hd(plans)["since"] == List.last(plans)["since"]
    end

    test "non-retryable notifies at once; ok forgets; started keeps count" do
      {p, st} = AutoResume.failed(%{}, "c", %{cls: "auth", label: "authentication", retryable: false}, 0)
      assert p["notify"] and p["in_s"] == nil and st == %{}
      {_, st} = AutoResume.failed(%{}, "c", @net, 0)
      assert AutoResume.pending?(st, "c")
      st = AutoResume.started(st, "c")
      refute AutoResume.pending?(st, "c")
      assert AutoResume.streak(st, "c") == 1
      assert AutoResume.ok(st, "c") == %{}
      assert AutoResume.config(%{"enabled" => false}).enabled == false
    end
  end

  describe "Items" do
    test "report wake classes" do
      assert Items.report(%{"session" => "c", "reason" => "done"}, 0) == nil

      assert %{"needs" => true, "line" => "c done (next: manager): x"} =
               Items.report(%{"session" => "c", "reason" => "done", "next" => "manager", "takeaway" => "x"}, 0)

      assert %{"needs" => true} = Items.report(%{"session" => "c", "reason" => "blocked"}, 0)
      assert Items.report(%{"session" => "c", "reason" => "errored", "retrying" => true}, 0) == nil
      assert Items.turn_end("c", %{"outcome" => "errored"}, %{"auto_retrying" => true}, 0) == nil
      assert %{"key" => "report:c", "needs" => true} = Items.turn_end("c", %{"outcome" => "aborted"}, nil, 0)
      assert Items.turn_end("c", %{"outcome" => "aborted", "stopped_by" => "lili"}, nil, 0) == nil
      assert %{"needs" => true} = Items.action(%{"id" => "a1", "status" => "failed"}, 0)
      assert %{"needs" => false} = Items.action(%{"id" => "a1", "status" => "succeeded"}, 0)
    end
  end

  test "a child's failed-for-good turn, next: manager report and action outcome wake the manager in one coalesced digest",
       %{dir: dir} do
    # 1 s group window: the three calls below must land in one digest, and the 150 ms refute must end before the flush even when the box is loaded
    s = start(dir, group_wait_ms: 1_000)

    assert %{"notify" => true, "in_s" => nil} =
             Server.turn_ended(s, "c1", %{"outcome" => "errored", "error" => "invalid api key 401", "name" => "kid"})

    :ok =
      Server.report(s, %{
        "session" => "c2",
        "name" => "two",
        "reason" => "done",
        "next" => "manager",
        "takeaway" => "ready"
      })

    :ok = Server.action_outcome(s, %{"id" => "deploy", "name" => "deploy", "status" => "failed"})
    refute_receive {:delivered, _, _, _}, 150
    assert_receive {:delivered, "mgr", text, "follow_up"}, 2_000
    assert text =~ "3 things need the manager"
    assert text =~ "kid errored"
    assert text =~ "two done (next: manager)"
    assert text =~ "action deploy failed"
    refute_receive {:delivered, _, _, _}, 200
    assert length(saved(dir)["wakes"]) == 3
    GenServer.stop(s)
  end

  test "a manager line is queued, and a failure line wakes the manager", %{dir: dir} do
    s = start(dir, group_wait_ms: 100)
    :ok = Server.line(s, "line:w:1", "[polianka action] deploy for w failed: exit 1", true)
    assert_receive {:delivered, "mgr", text, "follow_up"}, 2_000
    assert text =~ "deploy for w failed"
    GenServer.stop(s)
  end

  test "the default coalescing window is 60 s and a quiet later report drops the need", %{dir: dir} do
    s = start(dir, [])
    :ok = Server.report(s, %{"session" => "c", "reason" => "blocked"})
    assert [%{"key" => "report:c"}] = saved(dir)["pending"]
    assert :sys.get_state(s).q.group_wait_ms == 60_000
    :ok = Server.report(s, %{"session" => "c", "reason" => "done"})
    assert saved(dir)["pending"] == []
    GenServer.stop(s)
  end

  test "the queue is persisted and re-armed after a restart", %{dir: dir} do
    s = start(dir, group_wait_ms: 60_000)
    :ok = Server.report(s, %{"session" => "c", "reason" => "blocked", "takeaway" => "stuck"})
    GenServer.stop(s)
    s = start(dir, group_wait_ms: 200)
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "c blocked: stuck"
    GenServer.stop(s)
  end

  test "a retryable failure auto-resumes the session; no manager wake while retrying", %{dir: dir} do
    s = start(dir, auto_resume: %{"delays_s" => [0.1]}, group_wait_ms: 0)
    plan = Server.turn_ended(s, "c1", %{"outcome" => "errored", "error" => "ECONNRESET"})
    assert %{"in_s" => 0.1, "auto_retrying" => true, "notify" => false, "attempts" => 0} = plan
    assert_receive {:delivered, "c1", "Resume your task. Your last turn stopped on network.", "follow_up"}, 2_000
    refute_receive {:delivered, "mgr", _, _}, 100
    assert %{"attempts" => 1} = Server.turn_ended(s, "c1", %{"outcome" => "errored", "error" => "ECONNRESET"})
    nil = Server.turn_ended(s, "c1", %{"outcome" => "done"})
    assert saved(dir)["resume"] == %{}
    GenServer.stop(s)
  end

  test "a pending auto-resume survives a restart; turn_started and resume_ok skip it", %{dir: dir} do
    s = start(dir, auto_resume: %{"delays_s" => [0.3]})
    Server.turn_ended(s, "c1", %{"outcome" => "errored", "error" => "overloaded"})
    Server.turn_ended(s, "c2", %{"outcome" => "errored", "error" => "overloaded"})
    :ok = Server.turn_started(s, "c2")
    GenServer.stop(s)
    s = start(dir, resume_ok: fn sid -> sid != "c3" end)
    assert_receive {:delivered, "c1", "Resume your task." <> _, _}, 2_000
    refute_receive {:delivered, "c2", _, _}, 400
    GenServer.stop(s)
  end

  test "a failed manager turn holds its accepted batch: no instant re-send, it rides with the auto-resume in one turn",
       %{dir: dir} do
    s = start(dir, auto_resume: %{"delays_s" => [0.2]}, group_wait_ms: 0)
    :ok = Server.line(s, "l1", "build failed on main", true)
    assert_receive {:delivered, "mgr", first, "follow_up"}, 2_000
    assert first =~ "build failed on main"
    send(s, {:session_event, "mgr", %{"ev" => "turn_failed"}})
    refute_receive {:delivered, "mgr", _, _}, 400
    assert Server.held?(:sys.get_state(s))
    Server.turn_ended(s, "mgr", %{"outcome" => "errored", "error" => "ECONNRESET"})
    assert_receive {:delivered, "mgr", again, "follow_up"}, 2_000
    assert again =~ "Resume your task"
    assert again =~ "build failed on main"
    refute_receive {:delivered, "mgr", _, _}, 300
    refute Server.held?(:sys.get_state(s))
    GenServer.stop(s)
  end

  test "a held batch leaves with the next manager turn someone else starts", %{dir: dir} do
    s = start(dir, group_wait_ms: 0)
    :ok = Server.line(s, "l1", "deploy failed", true)
    assert_receive {:delivered, "mgr", _, _}, 2_000
    send(s, {:session_event, "mgr", %{"ev" => "turn_failed"}})
    refute_receive {:delivered, "mgr", _, _}, 300
    :ok = Server.turn_started(s, "mgr")
    assert_receive {:delivered, "mgr", again, _}, 2_000
    assert again =~ "deploy failed"
    GenServer.stop(s)
  end

  test "a turn that fails while its batch is still being sent holds that batch", %{dir: dir} do
    me = self()
    # each send blocks until the test releases it, so the turn failure can land while the first send runs
    deliver = fn sid, text, how ->
      send(me, {:delivered, sid, text, how, self()})

      receive do
        :go -> :ok
      end
    end

    s = start(dir, group_wait_ms: 0, deliver: deliver)
    :ok = Server.line(s, "l1", "deploy failed", true)
    assert_receive {:delivered, "mgr", _, _, first}, 2_000
    send(s, {:session_event, "mgr", %{"ev" => "turn_failed"}})
    _ = :sys.get_state(s)
    send(first, :go)
    refute_receive {:delivered, "mgr", _, _, _}, 300
    :ok = Server.turn_started(s, "mgr")
    assert_receive {:delivered, "mgr", again, _, second}, 2_000
    assert again =~ "deploy failed"
    send(second, :go)
    GenServer.stop(s)
  end
end
