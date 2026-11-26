defmodule Polianka.Contract.CommandGapsTest do
  @moduledoc """
  Known gaps G1-G8 of the command path (spec 06). Each test states the TARGET behaviour and is tagged
  `:known_gap`: it fails on today's path and is excluded from the default run (see test/known_gaps.txt).
  Run with `mix test test/contract/command_gaps_test.exs --include known_gap`.
  """
  use ExUnit.Case, async: false
  @moduletag :contract
  @moduletag :tmp_dir

  alias Polianka.Topic

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    unless Process.whereis(Polianka.Commands.QueueSup) do
      start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})
    end

    dir = Path.join(System.tmp_dir!(), "pe_gaps_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :gaps_topic_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    old = Application.get_env(:polianka, Polianka.Topic)

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    on_exit(fn ->
      if old,
        do: Application.put_env(:polianka, Polianka.Topic, old),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    {:ok, store: store}
  end

  setup do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn edge, id, frame ->
      send(me, {:native, self(), edge, id, frame})

      receive do
        {:reply, r} -> r
      after
        2000 -> {:error, "no reply"}
      end
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)
    :ok
  end

  defp create(name) do
    me = self()

    {:ok, r} =
      Topic.create(name,
        host: "edge-a",
        command: fn e, idem_key, cmd ->
          send(me, {:spawn, e, idem_key, cmd})
          {:ok, "pending"}
        end
      )

    r
  end

  defp msg_cmd(m, text),
    do: %{
      "op" => "rpc",
      "node" => m,
      "session" => m,
      "actor" => "human",
      "args" => %{"rpc" => %{"type" => "prompt", "message" => text}}
    }

  test "G1 the frame a native command sends to the edge carries the command id as cmd_id" do
    %{topic: t, manager: m} = create("g1 #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, msg_cmd(m, "hello"))
    assert_receive {:native, _task, "edge-a", _id, frame}
    assert frame["cmd_id"] == c["id"]
  end

  test "G2 an input.delivered that reaches the topic through catch-up marks the command delivered", %{store: store} do
    %{topic: t, manager: m} = create("g2 #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, msg_cmd(m, "hello"))
    assert_receive {:native, task, _, _, _}
    send(task, {:reply, {:ok, %{"accepted" => true, "queued" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)

    ev = %{
      "id" => "ev-g2-#{System.unique_integer([:positive])}",
      "type" => "input.delivered",
      "class" => "behavior",
      "origin" => "edge",
      "node" => m,
      "ts" => "2026-11-25T00:00:00Z",
      "payload" => %{"node" => m, "cmd_id" => c["id"], "how" => "steer", "at" => "2026-11-25T00:00:00Z"}
    }

    {:ok, _} = Polianka.EventStore.append(store, t, [ev])
    pid = Topic.whereis(t)
    send(pid, {:appended, t, [%{"seq" => 1_000_000}]})
    _ = :sys.get_state(pid)
    {:ok, got} = Topic.get_command(t, c["id"])
    assert got["delivered"]
  end

  test "G4 a native command still in flight when the topic server restarts is sent again" do
    %{topic: t, manager: m} = create("g4 #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, msg_cmd(m, "once more"))
    assert_receive {:native, _task, "edge-a", _, _}
    # the core restarts: the command queue goes and the cell (rest_for_one) takes the topic server with it
    old = Topic.whereis(t)
    GenServer.stop(Polianka.Commands.Queue.whereis(t), :simulated_crash)
    for _ <- 1..50, Topic.whereis(t) in [nil, old], do: Process.sleep(20)
    {:ok, _} = Topic.ensure_started(t)
    assert_receive {:native, _task2, "edge-a", id, _}, 2_000
    assert id == c["id"]
  end

  test "G6 a message command that timed out in the runtime mailbox names why it waits and until when" do
    reply =
      Polianka.Edge.Runtime.timed_out(self(), %{
        "op" => "rpc",
        "session" => "s1",
        "rpc" => %{"type" => "prompt", "message" => "hi"}
      })

    assert reply["waiting"]["reason"] && reply["waiting"]["until"]
  end

  test "G7 command events project to a commands row with a final state" do
    ev = fn type, p ->
      %{
        "id" => "e-#{type}",
        "topic" => "t",
        "seq" => 1,
        "type" => type,
        "class" => "control",
        "origin" => "core",
        "ts" => "2026-11-25T00:00:00Z",
        "payload" => p
      }
    end

    st = Polianka.Projection.new()
    st = Polianka.Projection.apply(st, ev.("command.created", %{"cmd_id" => "c1", "op" => "rpc", "target" => "s1"}))
    st = Polianka.Projection.apply(st, ev.("input.delivered", %{"node" => "s1", "cmd_id" => "c1", "how" => "steer"}))
    assert [%{"id" => "c1", "state" => "delivered"}] = Polianka.Projection.rows(st, "commands")
  end
end
