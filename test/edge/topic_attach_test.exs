defmodule Polianka.Edge.TopicAttachTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.{Runtime, TopicEdge}
  alias Polianka.Edge.Runtime.Lease
  alias Polianka.Edge.TopicEdge.{Boot, State}

  @moduletag :tmp_dir

  # the topics of one test run in their own node (supervisor, session table, env), as in production
  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"ta_node_#{System.unique_integer([:positive])}"
    opts = [name: name, root: dir, edge: "e1", boot: false, hosts: false, watch_rows: false, root_watch_ms: 0]
    start_supervised!({Runtime, opts}, id: name)
    {:ok, rt: name}
  end

  defp attach(rt, topic), do: Runtime.handle(rt, %{"op" => "topic_attach", "topic" => topic, "pid" => 4242})

  defp close(rt, topic),
    do: Runtime.handle(rt, %{"op" => "close_topic", "topic" => topic, "now" => true, "actor" => "lili"})

  defp spawn_cmd(sid, topic) do
    %{
      "op" => "spawn",
      "session" => sid,
      "topic" => topic,
      "role" => "worker",
      "name" => sid,
      "spawn" => %{"task" => "do it", "done_when" => "done"}
    }
  end

  defp prompt(sid, text, id) do
    %{
      "op" => "rpc",
      "session" => sid,
      "actor" => "human",
      "via" => "web",
      "id" => id,
      "rpc" => %{"type" => "prompt", "message" => text}
    }
  end

  # the topic edge's own state (one topic per edge process)
  defp edge_state(rt, topic), do: :sys.get_state(TopicEdge.whereis(rt, topic))

  test "a spawn while unattached is kept paused and runs only once the jcode attaches", %{rt: rt} do
    t = "ta-spawn"

    assert %{"accepted" => true, "queued" => true, "reason" => "topic_not_running", "detail" => detail} =
             Runtime.handle(rt, spawn_cmd("w1", t))

    assert detail == Lease.not_running()
    assert %{"status" => "paused", "status_reason" => "topic_not_running"} = Runtime.session_row(rt, "w1")

    assert %{"accepted" => true, "attached" => true, "was_attached" => false} = attach(rt, t)
    assert %{"accepted" => true} = reply = Runtime.handle(rt, spawn_cmd("w5", t))
    refute Map.has_key?(reply, "queued")
  end

  test "attach reports whether the lease was already held", %{rt: rt} do
    t = "ta-was"
    assert %{"was_attached" => false} = attach(rt, t)
    assert %{"was_attached" => true} = attach(rt, t)
  end

  test "close ends the lease: a spawn after close is kept paused until the next attach", %{rt: rt} do
    t = "ta-close"
    assert %{"accepted" => true} = attach(rt, t)
    assert %{"accepted" => true} = Runtime.handle(rt, spawn_cmd("w2", t))
    assert %{"accepted" => true} = close(rt, t)
    refute Lease.attached?(edge_state(rt, t))

    assert %{"accepted" => true, "queued" => true, "reason" => "topic_not_running"} =
             Runtime.handle(rt, spawn_cmd("w3", t))

    assert %{"status" => "paused"} = Runtime.session_row(rt, "w3")
  end

  test "close stops the topic's root process", %{rt: rt} do
    t = "ta-root"
    assert %{"accepted" => true} = attach(rt, t)
    root = spawn(fn -> Process.sleep(:infinity) end)
    :sys.replace_state(TopicEdge.whereis(rt, t), fn st -> %{st | roots: Map.put(st.roots, t, root)} end)
    ref = Process.monitor(root)

    assert %{"accepted" => true} = close(rt, t)
    assert_receive {:DOWN, ^ref, :process, ^root, _reason}, 1_000
    refute Map.has_key?(edge_state(rt, t).roots, t)
  end

  test "a message that would start a stopped session waits while unattached and is not started", %{rt: rt} do
    t = "ta-msg"
    assert %{"accepted" => true} = attach(rt, t)
    assert %{"accepted" => true} = Runtime.handle(rt, spawn_cmd("w4", t))
    assert %{"accepted" => true} = close(rt, t)
    status = Runtime.sessions(rt)["w4"]["status"]
    assert status in ["paused", "killed"]

    reply = Runtime.handle(rt, prompt("w4", "hello", "p-1"))
    assert %{"accepted" => true, "queued" => true, "reason" => "topic_not_running"} = reply
    assert Runtime.sessions(rt)["w4"]["status"] == status
    assert [_] = edge_state(rt, t).refused

    assert %{"accepted" => true, "was_attached" => false} = attach(rt, t)
    assert edge_state(rt, t).refused == []
  end

  test "a topic's boot waits for its jcode to attach" do
    st = State.new(%{o: [], topic: "ta-boot"})
    ref = make_ref()
    assert {:noreply, st} = Boot.await(st, {self(), ref})
    assert_receive {^ref, :ok}
    assert st.unattached_boot
    refute st.booted
    assert st.boot_waiters == []
  end
end
