defmodule Polianka.Root.ServerTest do
  use ExUnit.Case, async: false
  alias Polianka.Root.{MgrQueue, Server}

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    dir = Path.join(System.tmp_dir!(), "root-srv-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp item(key, needs \\ true), do: %{"key" => key, "kind" => "report", "needs" => needs, "line" => "#{key} blocked", "item" => %{"name" => key}}

  defp deliver_to(pid), do: fn sid, text, how -> send(pid, {:delivered, sid, text, how}); :ok end

  defp start(dir, extra) do
    {:ok, pid} = Server.start_link(Keyword.merge([topic: "t", root_sid: "mgr", dir: dir, sweep_ms: 3_600_000], extra))
    Process.unlink(pid)
    pid
  end

  defp saved(dir), do: dir |> Path.join("root.json") |> File.read!() |> JSON.decode!()

  test "an item is delivered to the manager as one digest and confirmed", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", text, "follow_up"}, 2_000
    assert text =~ "[polianka] a needs the manager"
    eventually(fn -> saved(dir)["inflight"] == [] and saved(dir)["pending"] == [] end)
    GenServer.stop(s)
  end

  test "killed mid-queue: the unconfirmed batch is re-sent exactly once after restart", %{dir: dir} do
    me = self()
    # first incarnation: the delivery hangs (pi never consumed it), then the server is killed
    hang = fn sid, text, _ -> send(me, {:hung, sid, text}); Process.sleep(:infinity) end
    s1 = start(dir, deliver: hang, deliver_ms: 60_000)
    :ok = Server.enqueue(s1, item("a"))
    :ok = Server.enqueue(s1, item("b", false))
    assert_receive {:hung, "mgr", _}, 2_000
    assert [%{"items" => items}] = saved(dir)["inflight"]
    assert Enum.map(items, & &1["key"]) |> Enum.sort() == ["a", "b"]
    Process.exit(s1, :kill)

    s2 = start(dir, deliver: deliver_to(me))
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "a blocked" and text =~ "b blocked"
    refute_receive {:delivered, _, _, _}, 300
    eventually(fn -> saved(dir)["inflight"] == [] and saved(dir)["pending"] == [] end)
    GenServer.stop(s2)

    # a third start has nothing left to send
    s3 = start(dir, deliver: deliver_to(me))
    refute_receive {:delivered, _, _, _}, 300
    GenServer.stop(s3)
  end

  test "a failed or timed-out delivery keeps the batch and retries", %{dir: dir} do
    me = self()
    n = :counters.new(1, [])
    flaky = fn sid, text, how ->
      :counters.add(n, 1, 1)
      case :counters.get(n, 1) do
        1 -> throw(:boom)
        2 -> Process.sleep(:infinity)
        _ -> send(me, {:delivered, sid, text, how}); :ok
      end
    end

    s = start(dir, deliver: flaky, deliver_ms: 100, retry_ms: 50)
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", _, _}, 3_000
    assert :counters.get(n, 1) == 3
    eventually(fn -> saved(dir)["inflight"] == [] end)
    GenServer.stop(s)
  end

  test "not ready: nothing goes out until ready, then one batch", %{dir: dir} do
    ready = :atomics.new(1, [])
    s = start(dir, deliver: deliver_to(self()), ready: fn -> :atomics.get(ready, 1) == 1 end, retry_ms: 50)
    :ok = Server.enqueue(s, item("a"))
    :ok = Server.enqueue(s, item("b"))
    refute_receive {:delivered, _, _, _}, 200
    :atomics.put(ready, 1, 1)
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "2 things need the manager"
    refute_receive {:delivered, _, _, _}, 200
    GenServer.stop(s)
  end

  test "group window: items wait for the window, then leave together", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()), group_wait_ms: 200)
    :ok = Server.enqueue(s, item("a"))
    :ok = Server.enqueue(s, item("b"))
    refute_receive {:delivered, _, _, _}, 100
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "2 things"
    GenServer.stop(s)
  end

  test "wakes, ledger, obligations and view survive a restart", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    assert Server.record_wake(s, "report", "x") == 1
    :ok = Server.append_ledger(s, [%{"id" => "T1"}])
    :ok = Server.update_obligations(s, &put_in(&1, ["msgs"], [%{"from" => "c1", "at" => "2026-01-01T00:00:00Z", "text" => "hi"}]))
    :ok = Server.put_view(s, %{"presence" => %{"present" => true}})
    Process.exit(s, :kill)

    s = start(dir, deliver: deliver_to(self()))
    st = Server.state(s)
    assert length(st.wakes) == 1 and st.ledger == [%{"id" => "T1"}] and length(st.obl["msgs"]) == 1
    v = Server.root_view(s, [%{"id" => "c1"}])
    assert v["presence"] == %{"present" => true} and v["root_sid"] == "mgr" and v["children"] == [%{"id" => "c1"}]
    assert Server.record_wake(s, "report", "y") == 2
    GenServer.stop(s)
  end

  test "answers are routed: manager steer/follow-up, child, held, handler", %{dir: dir} do
    me = self()
    s = start(dir, deliver: deliver_to(me), handler: fn h -> send(me, {:handled, elem(h, 1)}) end)

    assert {:manager, "ok", "steer"} = Server.deliver_answer(s, %{"id" => "a1"}, "ok", %{}, %{manager_idle: false})
    assert_receive {:delivered, "mgr", "ok", "steer"}, 1_000
    assert {:child, "c1", _} = Server.deliver_answer(s, %{"id" => "a2", "session" => "c1"}, "yes", %{}, %{children: %{"c1" => %{}}})
    assert_receive {:delivered, "c1", "yes", "follow_up"}, 1_000
    assert {:hold, "c2", "t\nX"} =
             Server.deliver_answer(s, %{"id" => "a3", "session" => "c2", "gate" => %{"module" => "m"}}, "t", %{},
               %{children: %{"c2" => %{"restart_pending" => true}}, extra: fn :module_gate, _, _ -> "X" end})
    assert [%{"ask" => "a3"}] = Server.state(s).held
    assert {:handler, :actions, _, _} = Server.deliver_answer(s, %{"id" => "a4", "irreversible_class" => "action"}, "t", %{})
    assert_receive {:handled, :actions}, 1_000
    assert {:unknown, "zz"} = Server.deliver_answer(s, %{"id" => "a5", "session" => "zz"}, "t", %{})
    GenServer.stop(s)
  end

  test "overdue obligations owed by the manager wake it once", %{dir: dir} do
    now = 1_795_176_000_000
    s = start(dir, deliver: deliver_to(self()), now: fn -> now end, sweep_ms: 50)
    :ok = Server.update_obligations(s, &put_in(&1, ["msgs"], [%{"from" => "c1", "at" => "2026-11-20T11:00:00.000Z", "text" => "hello"}]))
    :ok = Server.put_view(s, %{"obligation_children" => [%{"s" => %{"id" => "c1", "name" => "alpha", "status" => "idle"}, "run" => %{}}]})
    assert_receive {:delivered, "mgr", text, _}, 2_000
    assert text =~ "alpha waits on you · 1h"
    refute_receive {:delivered, _, _, _}, 300
    GenServer.stop(s)
  end

  test "stale release watch relaunches when idle", %{dir: dir} do
    me = self()
    rel = %{mine: "A", live: fn -> "B" end, relaunch: fn sha -> send(me, {:relaunch, sha}) end}
    t = :atomics.new(1, [])
    s = start(dir, release: rel, sweep_ms: 30, now: fn -> :atomics.add_get(t, 1, 60_000) end)
    assert_receive {:relaunch, "B"}, 2_000
    assert %{"B" => %{"n" => 1}} = Server.state(s).watch.attempts
    GenServer.stop(s)
  end

  test "code_change upgrades a v0 state (no held list)", %{dir: dir} do
    s = start(dir, deliver: deliver_to(self()))
    :sys.suspend(s)
    :sys.replace_state(s, &Map.delete(&1, :held))
    :ok = :sys.change_code(s, Server, "0", [])
    :sys.resume(s)
    assert Server.state(s).held == []
    assert Server.__info__(:attributes)[:vsn] == [1]
    GenServer.stop(s)
  end

  test "MgrQueue.flush keeps the batch when send throws or exits" do
    for bad <- [fn _ -> throw(:x) end, fn _ -> exit(:y) end, fn _ -> raise "z" end] do
      q = MgrQueue.new() |> MgrQueue.add(%{"key" => "a", "at" => "2026-01-01T00:00:00Z", "needs" => true, "line" => "l"})
      assert {false, q} = MgrQueue.flush(q, now: 0, send: bad)
      assert Enum.map(q.pending, & &1["key"]) == ["a"] and q.inflight == []
    end
  end

  defp eventually(f, n \\ 50) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("condition not met")
      true -> Process.sleep(40); eventually(f, n - 1)
    end
  end
end
