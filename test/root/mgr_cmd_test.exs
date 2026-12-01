defmodule Polianka.Root.MgrCmdTest do
  use ExUnit.Case, async: false
  alias Polianka.Root.{MgrCmd, Server}

  setup_all do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    unless Process.whereis(Polianka.Registry), do: start_supervised!({Registry, keys: :unique, name: Polianka.Registry})

    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    dir = Path.join(System.tmp_dir!(), "pe_mgrcmd_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: :mgrcmd_store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    :ok
  end

  setup do
    t = "mgrcmd_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "root-mc-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{t: t, dir: dir}
  end

  defp item(key),
    do: %{"key" => key, "kind" => "report", "needs" => true, "line" => "#{key} blocked", "item" => %{"name" => key}}

  defp start(t, dir, deliver, extra \\ []) do
    opts =
      [topic: t, root_sid: "mgr", dir: dir, sweep_ms: 3_600_000, group_wait_ms: 0, deliver: deliver] ++ extra

    {:ok, pid} = Server.start_link(opts)
    Process.unlink(pid)
    pid
  end

  test "a failed send is retried by the command queue, the batch ends once it is sent", %{t: t, dir: dir} do
    me = self()
    n = :counters.new(1, [])

    deliver = fn sid, text, how ->
      :counters.add(n, 1, 1)
      send(me, {:delivered, sid, text, how})
      if :counters.get(n, 1) == 1, do: {:error, :busy}, else: :ok
    end

    s = start(t, dir, deliver)
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, "mgr", text, "follow_up"}, 2_000
    assert text =~ ~r/\[mq_batch mq_[0-9a-f]+\]$/
    assert_receive {:delivered, "mgr", ^text, "follow_up"}, 2_000
    eventually(fn -> Server.state(s).q.inflight == [] end)
    refute_receive {:delivered, _, _, _}, 300
    GenServer.stop(s)
  end

  test "a dead command puts the items back to pending once, a second one drops them", %{t: t, dir: dir} do
    me = self()

    s =
      start(
        t,
        dir,
        fn _, _, _ ->
          send(me, :attempt)
          {:error, :bad_request}
        end,
        retry_ms: 50
      )

    :ok = Server.enqueue(s, item("a"))
    assert_receive :attempt, 2_000
    assert_receive :attempt, 2_000
    eventually(fn -> match?(%{inflight: [], pending: []}, Server.state(s).q) end)
    refute_receive :attempt, 300
    GenServer.stop(s)
  end

  test "a batch whose command queue died is handed to a new queue by the next sweep, under the same id", %{
    t: t,
    dir: dir
  } do
    me = self()
    n = :counters.new(1, [])

    deliver = fn _sid, text, _how ->
      :counters.add(n, 1, 1)
      send(me, {:delivered, text})
      if :counters.get(n, 1) == 1, do: Process.sleep(:infinity), else: :ok
    end

    s = start(t, dir, deliver, deliver_ms: 60_000)
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, text}, 2_000
    queue = Polianka.Commands.Queue.whereis(t)
    ref = Process.monitor(queue)
    Process.exit(queue, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 2_000

    send(s, :sweep)
    assert_receive {:delivered, ^text}, 2_000
    eventually(fn -> Server.state(s).q.inflight == [] end)
    GenServer.stop(s)
  end

  test "a sweep while the command queue is stuck leaves the server responsive", %{t: t, dir: dir} do
    me = self()

    deliver = fn _sid, text, _how ->
      send(me, {:delivered, text})
      Process.sleep(:infinity)
    end

    s = start(t, dir, deliver, deliver_ms: 60_000)
    :ok = Server.enqueue(s, item("a"))
    assert_receive {:delivered, _}, 2_000
    queue = Polianka.Commands.Queue.whereis(t)
    :sys.suspend(queue)
    on_exit(fn -> if Process.alive?(queue), do: :sys.resume(queue) end)

    # the hand-over of the open batch calls the stuck queue (5 s): the server must not wait for it
    send(s, :sweep)
    send(s, :sweep)
    assert %{q: %{inflight: [_]}} = :sys.get_state(s, 1_000)
    :sys.resume(queue)
    GenServer.stop(s)
  end

  test "submit without a manager session is an error, no redelivery state is kept" do
    assert MgrCmd.submit("no_sid_topic", nil, "b1", "x", fn _, _, _ -> :ok end) == :error
    assert Polianka.SlowLog.thresholds().root_call == 100
  end

  test "a restart resubmits an open batch with the exact text it was sent with, notice lines included", %{t: t} do
    me = self()
    deliver = fn sid, text, how -> send(me, {:resent, sid, text, how}) && :ok end
    b = %{"id" => "mq_notice1", "items" => [item("a")], "text" => "[polianka] a notice\n[mq_batch mq_notice1]"}
    q = MgrCmd.load_queue([topic: t, root_sid: "mgr", deliver: deliver], %{"inflight" => [b]}, 0)
    assert [%{"id" => "mq_notice1"}] = q.inflight
    assert_receive {:resent, "mgr", "[polianka] a notice\n[mq_batch mq_notice1]", "follow_up"}, 2_000

    # a row without the kept text (written before it was kept) falls back to the text built from its items
    b2 = %{"id" => "mq_old1", "items" => [item("b")]}
    MgrCmd.load_queue([topic: t, root_sid: "mgr", deliver: deliver], %{"inflight" => [b2]}, 0)
    assert_receive {:resent, "mgr", text, "follow_up"}, 2_000
    assert text =~ "b blocked" and text =~ "[mq_batch mq_old1]"
  end

  test "a batch saved as accepted (before a batch ended with its command) is closed on load, not sent again", %{t: t} do
    me = self()
    deliver = fn sid, text, how -> send(me, {:resent, sid, text, how}) && :ok end
    b = %{"id" => "mq_acc1", "items" => [item("a")], "accepted" => true, "acc" => 3}
    q = MgrCmd.load_queue([topic: t, root_sid: "mgr", deliver: deliver], %{"inflight" => [b]}, 0)
    assert q.inflight == [] and q.pending == []
    refute_receive {:resent, _, _, _}, 300
  end

  test "a batch that already ended is answered from the queue's memory on a resubmit, not sent again", %{t: t} do
    me = self()

    deliver = fn sid, text, how ->
      send(me, {:sent, sid, text, how})
      :ok
    end

    assert MgrCmd.submit(t, "mgr", "mq_done1", "hello", deliver) == :ok
    assert_receive {:sent, "mgr", "hello", "follow_up"}, 2_000
    assert_receive {:"$gen_cast", {:cmd_result, nil, %{"id" => "mgr:mq_done1"}}}, 2_000

    # the sweep hands the batch over again (its row was still open): the answer comes back, no second copy goes out
    assert MgrCmd.submit(t, "mgr", "mq_done1", "hello", deliver) == :ok
    assert_receive {:"$gen_cast", {:cmd_result, nil, %{"id" => "mgr:mq_done1"}}}, 2_000
    refute_receive {:sent, _, _, _}, 300
  end

  defp eventually(f, n \\ 50) do
    cond do
      f.() ->
        :ok

      n == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(40)
        eventually(f, n - 1)
    end
  end
end
