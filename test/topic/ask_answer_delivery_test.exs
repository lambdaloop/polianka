defmodule Polianka.Topic.AskAnswerDeliveryTest do
  # An answer to any ask card must reach the asking session. A plain answer the edge refuses for good leaves a visible
  # ask.answer_undelivered event; a noproc reply (the session node not up yet) is held and retried, not dropped.
  use ExUnit.Case, async: false

  alias Polianka.Topic

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_ask_delivery_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :ask_delivery_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    :ok
  end

  setup do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn edge, id, frame ->
      send(me, {:native, self(), edge, id, frame})

      receive do
        {:reply, r} -> r
      after
        5_000 -> {:error, "no reply"}
      end
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)
    :ok
  end

  defp create(name) do
    {:ok, r} = Topic.create(name, host: "edge-a", command: fn _e, _k, _c -> {:ok, "pending"} end)
    r
  end

  defp hello(t, m) do
    dir = Path.join(System.tmp_dir!(), "pe_ask_dir_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    %{
      "type" => "topic.hello",
      "node" => m,
      "payload" => %{
        "host" => "edge-a",
        "native" => true,
        "topic" => %{"id" => t, "name" => t, "root_session" => m, "folder" => dir}
      }
    }
  end

  # a plain (non-spec) answer to an ask card; the ask id is not on the topic, so the answer goes straight to the queue
  defp plain_answer(t, m, ask_id) do
    Topic.command(t, %{
      "op" => "answer_ask",
      "node" => m,
      "args" => %{"ask" => ask_id, "option" => "yes"},
      "actor" => "human",
      "via" => "web"
    })
  end

  # the event types the topic broadcast within `ms` (subscribe first)
  defp event_types(ms, acc \\ []) do
    receive do
      {:events, evs} -> event_types(ms, acc ++ Enum.map(evs, & &1["type"]))
    after
      ms -> acc
    end
  end

  # the events of one type the topic broadcast within `ms` (subscribe first)
  defp all_events(ms, acc \\ []) do
    receive do
      {:events, evs} -> all_events(ms, acc ++ evs)
    after
      ms -> acc
    end
  end

  defp events_of(type, ms, acc \\ []) do
    receive do
      {:events, evs} -> events_of(type, ms, acc ++ Enum.filter(evs, &(&1["type"] == type)))
    after
      ms -> acc
    end
  end

  test "a plain answer the edge refuses for good is recorded as undelivered, not silently closed" do
    %{topic: t, manager: m} = create("plain #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, _c} = plain_answer(t, m, "a_plain_refused")
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:error, "bad request"}})

    types = event_types(1000)
    assert "ask.answer_undelivered" in types
    refute "spec.answer_undelivered" in types
  end

  test "a plain answer that meets noproc past five attempts is held until the node is back, then delivered" do
    %{topic: t, manager: m} = create("held #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = plain_answer(t, m, "a_plain_held")

    for _ <- 1..6 do
      assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
      send(task, {:reply, {:error, {:down, :noproc}}})
    end

    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 15_000
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 15_000)

    refute "ask.answer_undelivered" in event_types(300)
  end

  test "a refused plain answer also tells the asking session, naming the ask and the option" do
    %{topic: t, manager: m} = create("notice #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, _c} = plain_answer(t, m, "a_notice_refused")
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:error, "bad request"}})

    assert_receive {:native, ntask, "edge-a", _, %{"op" => "rpc"} = frame}, 5_000
    assert frame["node"] == m
    message = get_in(frame, ["args", "rpc", "message"])
    assert message =~ "a_notice_refused"
    assert message =~ "option yes"
    send(ntask, {:reply, {:ok, %{"accepted" => true}}})
  end

  test "the notice is held through noproc like the answer, and it makes no notice of its own" do
    %{topic: t, manager: m} = create("noticeheld #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, _c} = plain_answer(t, m, "a_notice_held")
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:error, "bad request"}})

    for _ <- 1..6 do
      assert_receive {:native, ntask, "edge-a", _, %{"op" => "rpc"}}, 5_000
      send(ntask, {:reply, {:error, {:down, :noproc}}})
    end

    assert_receive {:native, ntask, "edge-a", _, %{"op" => "rpc"}}, 15_000
    send(ntask, {:reply, {:ok, %{"accepted" => true}}})
    refute_receive {:native, _, _, _, %{"op" => "rpc"}}, 300
    refute_receive {:native, _, _, _, %{"op" => "answer_ask"}}, 50
  end

  # drives resend the command: the newest send in the mailbox is the one still waiting for a reply
  defp last_send(task) do
    receive do
      {:native, newer, "edge-a", _, %{"op" => "answer_ask"}} -> last_send(newer)
    after
      300 -> task
    end
  end

  test "an answer the edge took leaves exactly one receipt" do
    %{topic: t, manager: m} = create("receipt #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = plain_answer(t, m, "a_receipt_ok")
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 15_000)

    types = event_types(500)
    assert Enum.count(types, &(&1 == "ask.answer_delivered")) == 1
    refute "ask.answer_undelivered" in types
  end

  test "an answer waiting past the stall mark is flagged once, and its receipt still comes" do
    Application.put_env(:polianka, :answer_stall_ms, 0)
    on_exit(fn -> Application.delete_env(:polianka, :answer_stall_ms) end)
    %{topic: t, manager: m} = create("stall #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = plain_answer(t, m, "a_stall")
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000

    send(Topic.whereis(t), :resume_open)
    [stalled] = events_of("ask.answer_stalled", 500)

    # the event says where the command was: the queue is up and holds it
    assert %{"queue_pid" => true, "holds_command" => true, "items" => n} = stalled["payload"]["queue"]
    assert n >= 1
    # and what the queue does with it: running its first attempt, with where that task is now
    assert %{"running" => true, "attempts" => 1, "stack" => stack} = stalled["payload"]["queue"]["mine"]
    assert is_binary(stack)

    send(Topic.whereis(t), :resume_open)
    assert events_of("ask.answer_stalled", 300) == []

    # the stall mark is 0 here, so each resume also drives the answer again: the last send is the live one
    send(last_send(task), {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 15_000)
    assert Enum.count(event_types(500), &(&1 == "ask.answer_delivered")) == 1
  end

  test "a stall event is still recorded when the send keeps failing, and says why" do
    Application.put_env(:polianka, :answer_stall_ms, 0)
    on_exit(fn -> Application.delete_env(:polianka, :answer_stall_ms) end)
    %{topic: t, manager: m} = create("failing #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = plain_answer(t, m, "a_failing")
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:error, {:down, :noproc}}})
    assert_receive {:native, task2, "edge-a", _, _}, 2_000
    send(task2, {:reply, {:error, {:down, :noproc}}})
    Process.sleep(30)

    send(Topic.whereis(t), :resume_open)
    evs = all_events(500)
    [stalled] = Enum.filter(evs, &(&1["type"] == "ask.answer_stalled"))
    assert %{"last_error" => err} = stalled["payload"]["queue"]["mine"]
    assert err =~ "noproc"

    # every redrive says the same, so a command that keeps failing shows its reason each time
    [redriven | _] = Enum.filter(evs, &(&1["type"] == "ask.answer_redriven"))
    assert %{"holds_command" => true} = redriven["payload"]["queue"]
    assert %{"last_error" => err2} = redriven["payload"]["queue"]["mine"]
    assert err2 =~ "noproc"
    assert c["id"] == redriven["payload"]["cmd"]
  end

  test "an answer whose first send hangs is driven again after the stall mark and then delivered once" do
    Application.put_env(:polianka, :answer_stall_ms, 0)
    on_exit(fn -> Application.delete_env(:polianka, :answer_stall_ms) end)
    %{topic: t, manager: m} = create("redrive #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = plain_answer(t, m, "a_redrive")
    assert_receive {:native, hung, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    ref = Process.monitor(hung)

    send(Topic.whereis(t), :resume_open)
    # the hung send is dropped and the same command goes out again at once
    assert_receive {:DOWN, ^ref, :process, ^hung, _}, 5_000
    assert_receive {:native, fresh, "edge-a", _, %{"op" => "answer_ask", "cmd_id" => id}}, 5_000
    assert id == c["id"]
    assert [%{"payload" => %{"redrive" => 1}}] = events_of("ask.answer_redriven", 500)

    send(last_send(fresh), {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 15_000)
    assert Enum.count(event_types(500), &(&1 == "ask.answer_delivered")) == 1
  end

  test "a restart while the answer is in flight sends it once and writes one receipt" do
    %{topic: t, manager: m} = create("restart #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = plain_answer(t, m, "a_restart")
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000

    # the topic resumes its open commands while the first send is still in flight: no second send goes out
    send(Topic.whereis(t), :resume_open)
    refute_receive {:native, _, _, _, %{"op" => "answer_ask"}}, 300

    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 15_000)
    refute_receive {:native, _, _, _, %{"op" => "answer_ask"}}, 300

    types = event_types(500)
    assert Enum.count(types, &(&1 == "ask.answer_delivered")) == 1
    refute "ask.answer_undelivered" in types
  end

  test "an answer given while the topic has no native edge waits as queued, then goes out once one is back" do
    %{topic: t, manager: m} = create("offline #{System.unique_integer([:positive])}")
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    no_native = put_in(hello(t, m), ["payload", "native"], false)
    {:ok, _} = Topic.append(t, [no_native])

    {:ok, c} = plain_answer(t, m, "a_offline_first")
    assert c["status"] == "queued"
    refute_receive {:native, _, _, _, %{"op" => "answer_ask"}}, 200

    {:ok, _} = Topic.append(t, [hello(t, m)])
    send(Topic.whereis(t), :resume_open)

    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, done} = Topic.await_command(t, c["id"], 15_000)
    assert done["status"] == "ok"

    types = event_types(500)
    assert Enum.count(types, &(&1 == "ask.answer_delivered")) == 1
    refute "ask.answer_undelivered" in types
  end

  test "an answer still without a receipt after two redrives is escalated to its session once" do
    Application.put_env(:polianka, :answer_stall_ms, 0)
    on_exit(fn -> Application.delete_env(:polianka, :answer_stall_ms) end)
    %{topic: t, manager: m} = create("escalate #{System.unique_integer([:positive])}")
    {:ok, _} = Topic.append(t, [hello(t, m)])
    {:ok, _} = Registry.register(Polianka.Registry, {:edge_rt_sid, m}, nil)
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = plain_answer(t, m, "a_escalate")
    assert_receive {:native, _hung, "edge-a", _, %{"op" => "answer_ask"}}, 5_000

    send(Topic.whereis(t), :resume_open)
    assert_receive {:native, _, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    assert events_of("ask.answer_escalated", 200) == []

    send(Topic.whereis(t), :resume_open)
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    assert_receive {:"$gen_cast", {:host_note, ^m, text, :steer}}, 2_000
    assert text =~ "a_escalate"
    assert text =~ "Treat this as her answer"
    assert [_] = events_of("ask.answer_escalated", 500)

    send(Topic.whereis(t), :resume_open)
    assert events_of("ask.answer_escalated", 300) == []
    refute_receive {:"$gen_cast", {:host_note, ^m, _, :steer}}, 100

    send(last_send(task), {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 15_000)
    assert Enum.count(event_types(500), &(&1 == "ask.answer_delivered")) == 1
  end
end
