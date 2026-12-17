defmodule Polianka.Commands.QueueTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Polianka.Commands.Queue

  setup do
    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    {:ok, topic: "q-#{System.unique_integer([:positive])}"}
  end

  # a command whose attempts wait for the test: {:try, id, pid} then the test answers {:ans, reply}
  defp item(id, node, extra \\ %{}) do
    me = self()
    now = DateTime.to_iso8601(DateTime.utc_now())
    cmd = Map.merge(%{"id" => id, "op" => "rpc", "node" => node, "created_at" => now}, extra)

    attempt = fn ->
      send(me, {:try, id, self()})

      receive do
        {:ans, r} -> r
      end
    end

    %{id: id, cmd: cmd, frame: %{"op" => "rpc"}, reply_to: me, send: attempt}
  end

  defp result(id) do
    receive do
      {:"$gen_cast", {:cmd_result, nil, %{"id" => ^id} = f}} -> f
    after
      3_000 -> flunk("no result for #{id}")
    end
  end

  test "a submit that arrives while the queue is idle-stopping goes to a fresh queue", %{topic: t} do
    Queue.submit(t, item("first", "s1"))
    assert_receive {:try, "first", p0}
    send(p0, {:ans, {:ok, %{}}})
    assert result("first")["ok"]
    old = Queue.whereis(t)
    # the idle message is already in the mailbox when the submit arrives: the queue stops right before it
    :sys.suspend(old)
    send(old, :idle)
    ref = Process.monitor(old)
    late = item("late", "s1")
    task = Task.async(fn -> Queue.submit(t, late) end)
    assert Polianka.TestWait.until(fn -> Process.info(old, :message_queue_len) |> elem(1) >= 2 end, 2_000)
    :sys.resume(old)
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    assert Task.await(task) == :ok
    assert_receive {:try, "late", p1}, 2_000
    send(p1, {:ans, {:ok, %{}}})
    assert result("late")["ok"]
    assert Queue.whereis(t) != old
  end

  test "B225: a send that answered just as its timeout fired is not timed out and retried", %{topic: t} do
    Queue.submit(t, item("slow", "s1") |> Map.put(:attempt_ms, 600_000))
    assert_receive {:try, "slow", task}, 2_000
    q = Queue.whereis(t)
    ref = Process.monitor(task)
    [{ref_of_task, _}] = :sys.get_state(q).running |> Map.values()
    :sys.suspend(q)
    # the timeout is in the queue's mailbox first, the (successful) answer lands behind it
    send(q, {:attempt_timeout, ref_of_task, task})
    send(task, {:ans, {:ok, %{"accepted" => true}}})
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    :sys.resume(q)
    assert result("slow")["ok"]
    refute_receive {:try, "slow", _}, 500
  end

  test "an answer on its own lane is sent while a hung message holds the node lane", %{topic: t} do
    Queue.submit(t, item("msg", "s1"))
    assert_receive {:try, "msg", _hung}, 2_000

    Queue.submit(t, item("ans", "s1") |> Map.put(:lane, {:cmd, "ans"}))
    assert_receive {:try, "ans", p}, 2_000
    send(p, {:ans, {:ok, %{}}})
    assert result("ans")["ok"]
  end

  test "without its own lane an answer waits behind the hung send of its node", %{topic: t} do
    Queue.submit(t, item("msg", "s1"))
    assert_receive {:try, "msg", _hung}, 2_000
    Queue.submit(t, item("ans", "s1"))
    refute_receive {:try, "ans", _}, 300
  end

  test "a redrive replaces the hung attempt of its id and kills the old task", %{topic: t} do
    Queue.submit(t, item("ans", "s1") |> Map.put(:attempt_ms, 600_000))
    assert_receive {:try, "ans", old}, 2_000
    ref = Process.monitor(old)

    Queue.submit(t, item("ans", "s1") |> Map.put(:attempt_ms, 600_000) |> Map.put(:redrive, true))
    assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000
    assert_receive {:try, "ans", fresh}, 2_000
    refute fresh == old
    send(fresh, {:ans, {:ok, %{}}})
    assert result("ans")["ok"]
    assert [] = Queue.snapshot(t)
  end

  test "a redrive of an id the queue does not hold is sent like a new item", %{topic: t} do
    Queue.submit(t, item("ans", "s1") |> Map.put(:redrive, true))
    assert_receive {:try, "ans", p}, 2_000
    send(p, {:ans, {:ok, %{}}})
    assert result("ans")["ok"]
  end

  test "a hung send is killed after its attempt bound, says where it hung, and the retry goes out", %{topic: t} do
    Queue.submit(t, item("hung", "s1") |> Map.put(:attempt_ms, 150))
    assert_receive {:try, "hung", first}, 2_000
    # while it hangs the snapshot says it is running, how long, and the top of its stack
    assert [%{id: "hung", running: true, running_ms: ms, stack: stack}] = Queue.snapshot(t)
    assert is_integer(ms) and is_binary(stack) and stack =~ "QueueTest"
    ref = Process.monitor(first)
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    assert_receive {:try, "hung", second}, 3_000
    send(second, {:ans, {:ok, %{"accepted" => true}}})
    f = result("hung")
    assert f["ok"]
    assert f["timing"]["attempts"] == 2
    assert f["timing"]["last_error"] =~ "send_timeout in "
  end

  def send_ok(pid, id) do
    send(pid, {:mfa_sent, id})
    {:ok, %{"accepted" => true}}
  end

  test "B073: a send given as {m, f, a} is called by the queue", %{topic: t} do
    base = item("mfa", "s1")
    Queue.submit(t, %{base | send: {__MODULE__, :send_ok, [self(), "mfa"]}})
    assert_receive {:mfa_sent, "mfa"}, 2_000
    assert result("mfa")["ok"]
  end

  test "a poison command is dead after 5 attempts and later commands still go out", %{topic: t} do
    Queue.submit(t, item("bad", "s1"))
    Queue.submit(t, item("good", "s1"))

    for _ <- 1..5 do
      assert_receive {:try, "bad", pid}, 3_000
      send(pid, {:ans, {:error, :busy}})
    end

    f = result("bad")
    refute f["ok"]
    assert f["error"] =~ "dead after 5 attempts"
    assert_receive {:try, "good", pid}, 1_000
    send(pid, {:ans, {:ok, %{"accepted" => true}}})
    assert result("good")["ok"]
    refute_receive {:try, "bad", _}, 200
  end

  test "a permanent error is dead at once", %{topic: t} do
    Queue.submit(t, item("p", "s1"))
    assert_receive {:try, "p", pid}
    send(pid, {:ans, {:error, "no such session"}})
    assert result("p")["error"] =~ "dead after 1 attempts"
  end

  test "a steer overtakes a queued follow_up for the same node", %{topic: t} do
    Queue.submit(t, item("head", "s1"))
    assert_receive {:try, "head", head}
    Queue.submit(t, item("fu", "s1", %{"rpc" => %{"type" => "follow_up"}}))
    Queue.submit(t, item("st", "s1", %{"rpc" => %{"type" => "steer"}}))
    send(head, {:ans, {:ok, %{}}})
    assert_receive {:try, "st", p1}, 1_000
    refute_receive {:try, "fu", _}, 100
    send(p1, {:ans, {:ok, %{}}})
    assert_receive {:try, "fu", p2}, 1_000
    send(p2, {:ans, {:ok, %{}}})
  end

  test "a result says how long its command waited and which command it waited behind", %{topic: t} do
    Queue.submit(t, item("blocker", "n1"))
    assert_receive {:try, "blocker", pb}
    Queue.submit(t, item("waiter", "n1"))
    Process.sleep(150)
    send(pb, {:ans, {:ok, %{}}})
    assert_receive {:try, "waiter", pw}
    send(pw, {:ans, {:ok, %{}}})

    waited = result("waiter")["timing"]
    assert waited["blocked_by"] == %{"op" => "rpc", "id" => "blocker"}
    assert waited["queued_ms"] >= 100
    assert waited["attempts"] == 1
    assert result("blocker")["timing"]["blocked_by"] == nil
  end

  test "a retried send reports its attempts and the last error", %{topic: t} do
    Queue.submit(t, item("retry", "n2"))
    assert_receive {:try, "retry", p1}
    send(p1, {:ans, {:error, {:down, :noproc}}})
    assert_receive {:try, "retry", p2}, 2_000
    send(p2, {:ans, {:ok, %{}}})

    timing = result("retry")["timing"]
    assert timing["attempts"] == 2
    assert timing["last_error"] =~ "noproc"
    assert timing["blocked_by"] == nil
  end

  test "the snapshot of a command waiting to retry shows its last error as text", %{topic: t} do
    Queue.submit(t, item("waiting", "n3"))
    assert_receive {:try, "waiting", p1}
    send(p1, {:ans, {:error, {:down, :noproc}}})
    assert_receive {:try, "waiting", p2}, 2_000
    send(p2, {:ans, {:error, {:down, :noproc}}})
    Process.sleep(30)

    # a term such as `{:down, :noproc}` cannot be written to an event: the snapshot carries it as text
    assert [%{id: "waiting", last_error: err}] = Queue.snapshot(t)
    assert is_binary(err) and err =~ "noproc"
    assert is_binary(JSON.encode!(%{"e" => err}))
  end

  test "a result stamps when its command was submitted, received by the queue and launched", %{topic: t} do
    submitted = System.os_time(:millisecond)
    Queue.submit(t, Map.put(item("stamped", "n3"), :submitted_ms, submitted))
    assert_receive {:try, "stamped", p}
    send(p, {:ans, {:ok, %{}}})

    timing = result("stamped")["timing"]
    assert timing["submitted_ms"] == submitted
    assert timing["received_ms"] >= submitted
    assert timing["launched_ms"] >= timing["received_ms"]
  end

  test "different nodes do not wait for each other", %{topic: t} do
    Queue.submit(t, item("a", "s1"))
    Queue.submit(t, item("b", "s2"))
    assert_receive {:try, "a", _}
    assert_receive {:try, "b", _}, 500
  end

  test "an id handed over again is sent once and answers the new owner", %{topic: t} do
    Queue.submit(t, item("dup", "s1"))
    assert_receive {:try, "dup", pid}
    Queue.submit(t, item("dup", "s1"))
    refute_receive {:try, "dup", _}, 200
    send(pid, {:ans, {:ok, %{}}})
    assert result("dup")["ok"]
  end

  test "sweep expires a queued command past its 24 h message deadline", %{topic: t} do
    Queue.submit(t, item("hold", "s1"))
    assert_receive {:try, "hold", _}
    old = DateTime.utc_now() |> DateTime.add(-25 * 3600) |> DateTime.to_iso8601()
    Queue.submit(t, item("old", "s1", %{"created_at" => old}))
    Queue.sweep(t)
    f = result("old")
    refute f["ok"]
    assert f["error"] =~ "expired"
  end

  test "a retried command is aged from its retry, not from its first creation", %{topic: t} do
    old = DateTime.utc_now() |> DateTime.add(-25 * 3600) |> DateTime.to_iso8601()
    now = DateTime.to_iso8601(DateTime.utc_now())
    Queue.submit(t, item("again", "s1", %{"created_at" => old, "retried_at" => now}))
    assert_receive {:try, "again", pid}, 1_000
    send(pid, {:ans, {:error, :busy}})
    # a transient error one attempt in: it goes out again instead of ending expired
    assert_receive {:try, "again", pid}, 1_000
    send(pid, {:ans, {:ok, %{"accepted" => true}}})
    assert result("again")["ok"]
  end

  property "no command stays open: every submitted command ends with exactly one result", %{
    topic: t
  } do
    check all(
            plan <- list_of(member_of([:ok, :perm, :flaky, :old]), min_length: 1, max_length: 5),
            max_runs: 12
          ) do
      ids =
        for {k, i} <- Enum.with_index(plan),
            do: {"#{t}-#{i}-#{System.unique_integer([:positive])}", k, "s#{rem(i, 2)}"}

      for {id, k, node} <- ids do
        extra =
          if k == :old,
            do: %{
              "created_at" => DateTime.utc_now() |> DateTime.add(-25 * 3600) |> DateTime.to_iso8601()
            },
            else: %{}

        Queue.submit(t, item(id, node, extra))
      end

      answer = fn _id, k, n ->
        case {k, n} do
          {:ok, _} -> {:ok, %{}}
          {:flaky, 1} -> {:error, :busy}
          {:flaky, _} -> {:ok, %{}}
          _ -> {:error, "refused"}
        end
      end

      serve(ids, answer, %{}, length(ids))
      Queue.sweep(t)
      assert Queue.snapshot(t) == []
    end
  end

  # answer every attempt until each command has reported once
  defp serve(_ids, _answer, _tries, 0), do: :ok

  defp serve(ids, answer, tries, open) do
    receive do
      {:try, id, pid} ->
        {_, k, _} = List.keyfind(ids, id, 0)
        n = Map.get(tries, id, 0) + 1
        send(pid, {:ans, answer.(id, k, n)})
        serve(ids, answer, Map.put(tries, id, n), open)

      {:"$gen_cast", {:cmd_result, nil, %{"id" => id}}} ->
        assert id in Enum.map(ids, &elem(&1, 0))
        serve(ids, answer, tries, open - 1)
    after
      6_000 -> flunk("commands still open: #{open}")
    end
  end

  property "with random failures and queue restarts no command stays open", %{topic: t} do
    check all(
            plan <- list_of(member_of([:ok, :perm, :flaky]), min_length: 2, max_length: 5),
            kill_after <- integer(0..2),
            max_runs: 8
          ) do
      ids =
        for {k, i} <- Enum.with_index(plan),
            do: {"r#{t}-#{i}-#{System.unique_integer([:positive])}", k, "s#{rem(i, 2)}"}

      submit_all = fn -> for {id, _, node} <- ids, do: Queue.submit(t, item(id, node)) end
      submit_all.()
      for _ <- Enum.take([1, 2], kill_after), do: kill_queue(t)
      # the topic server hands over every id it still holds open, as resume_open does
      submit_all.()

      answer = fn _id, k, n ->
        case {k, n} do
          {:perm, _} -> {:error, "refused"}
          {:flaky, 1} -> {:error, :busy}
          _ -> {:ok, %{}}
        end
      end

      serve_until_quiet(ids, answer, %{}, MapSet.new())
      assert Queue.snapshot(t) == []
    end
  end

  defp wait_unregistered(t) do
    if Queue.whereis(t) do
      Process.sleep(5)
      wait_unregistered(t)
    end
  end

  defp kill_queue(t) do
    if pid = Queue.whereis(t) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
      wait_unregistered(t)
    end
  end

  # every id must report at least once (a killed queue may report twice, a restart redelivers)
  defp serve_until_quiet(ids, answer, tries, done) do
    if MapSet.size(done) == length(ids) do
      :ok
    else
      receive do
        {:try, id, pid} ->
          {_, k, _} = List.keyfind(ids, id, 0)
          n = Map.get(tries, id, 0) + 1
          send(pid, {:ans, answer.(id, k, n)})
          serve_until_quiet(ids, answer, Map.put(tries, id, n), done)

        {:"$gen_cast", {:cmd_result, nil, %{"id" => id}}} ->
          serve_until_quiet(ids, answer, tries, MapSet.put(done, id))
      after
        6_000 ->
          flunk("commands still open: #{inspect(Enum.map(ids, &elem(&1, 0)) -- MapSet.to_list(done))}")
      end
    end
  end

  test "a cell queue adopts a standalone queue of its topic instead of failing to start", %{topic: t} do
    Queue.submit(t, item("early", "s1"))
    assert_receive {:try, "early", pid1}, 3_000
    send(pid1, {:ans, {:error, :busy}})
    Process.sleep(50)
    old = Queue.whereis(t)
    assert is_pid(old)

    spec = Queue.cell_spec(t)
    {m, f, a} = spec.start
    assert {:ok, cell} = apply(m, f, a)
    on_exit(fn -> Process.exit(cell, :kill) end)

    refute Process.alive?(old)
    assert Queue.whereis(t) == cell
    # the adopted item goes out again from the cell's queue and still answers its owner
    assert_receive {:try, "early", pid2}, 5_000
    send(pid2, {:ans, {:ok, %{"accepted" => true}}})
    assert result("early")["ok"]
  end

  test "a send running at the handover is cut off, so the adopting queue's attempt is the only one", %{topic: t} do
    Queue.submit(t, item("run", "s1"))
    assert_receive {:try, "run", pid1}, 3_000
    ref = Process.monitor(pid1)

    {m, f, a} = Queue.cell_spec(t).start
    assert {:ok, cell} = apply(m, f, a)
    on_exit(fn -> Process.exit(cell, :kill) end)

    assert_receive {:DOWN, ^ref, :process, ^pid1, _}, 1_000
    assert_receive {:try, "run", pid2}, 5_000
    refute pid2 == pid1
    send(pid2, {:ans, {:ok, %{"accepted" => true}}})
    assert result("run")["ok"]
    refute_receive {:try, "run", _}, 200
  end

  test "a second cell queue of a topic leaves the live cell's queue alone", %{topic: t} do
    {m, f, a} = Queue.cell_spec(t).start
    assert {:ok, first} = apply(m, f, a)
    on_exit(fn -> Process.exit(first, :kill) end)

    assert {:error, {:already_started, ^first}} = apply(m, f, a)
    assert Process.alive?(first)
    assert Queue.whereis(t) == first
  end

  test "submit without the queue supervisor reports :no_supervisor", %{topic: t} do
    sup = Process.whereis(Polianka.Commands.QueueSup)
    Process.unregister(Polianka.Commands.QueueSup)
    on_exit(fn -> Process.register(sup, Polianka.Commands.QueueSup) end)
    assert Queue.submit(t, item("x", "s1")) == :no_supervisor
    assert Queue.snapshot(t) == []
  end

  @tag :latency
  test "30 sessions x 5 commands settle with p99 under 500 ms", %{topic: t} do
    me = self()
    t0 = System.monotonic_time(:microsecond)

    for s <- 1..30, c <- 1..5 do
      id = "L#{s}-#{c}"
      i = item(id, "s#{s}") |> Map.put(:send, fn -> {:ok, %{"accepted" => true}} end)
      Queue.submit(t, i)
    end

    lat =
      for _ <- 1..150 do
        receive do
          {:"$gen_cast", {:cmd_result, nil, %{"id" => "L" <> _}}} ->
            (System.monotonic_time(:microsecond) - t0) / 1000
        after
          5_000 -> flunk("load run did not finish")
        end
      end

    _ = me
    sorted = Enum.sort(lat)
    p = fn q -> Enum.at(sorted, min(149, trunc(150 * q))) |> Float.round(2) end

    IO.puts("command queue 30x5: p50 #{p.(0.5)} p95 #{p.(0.95)} p99 #{p.(0.99)} ms (submit to result)")

    assert p.(0.99) < 500
  end
end
