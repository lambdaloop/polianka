defmodule Polianka.Commands.FlagPathTest do
  use ExUnit.Case, async: false

  alias Polianka.Topic

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    unless Process.whereis(Polianka.Commands.QueueSup) do
      start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})
    end
    dir = Path.join(System.tmp_dir!(), "pe_cmdflag_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :cmd_flag_store
    start_supervised!({Polianka.EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off})
    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore, store_name: store, projection: Polianka.Projection, blobs: Polianka.Blobs)
    :ok
  end

  setup do
    me = self()
    Application.put_env(:polianka, :native_command_sender, fn edge, id, frame ->
      send(me, {:native, self(), edge, id, frame})
      receive do
        {:reply, r} -> r
      after
        2000 -> {:error, "no reply"}
      end
    end)
    on_exit(fn -> Application.delete_env(:polianka, :native_command_sender) end)
    :ok
  end

  defp create(name) do
    me = self()
    {:ok, r} = Topic.create(name, host: "edge-a", command: fn e, idem, cmd -> send(me, {:spawn, e, idem, cmd}); {:ok, "pending"} end)
    r
  end

  test "flag off: a transient error is a single failed attempt" do
    %{topic: t, manager: m} = create("flagoff #{System.unique_integer([:positive])}")
    :ok = Polianka.Flags.set(:command_log, t, false, :cmd_flag_store)
    {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"})
    assert_receive {:native, task, _, _, _}
    send(task, {:reply, {:error, :busy}})
    {:ok, done} = Topic.await_command(t, c["id"], 2000)
    assert done["status"] != "ok"
    refute_receive {:native, _, _, _, _}, 400
  end

  test "flag on: a transient error is retried until the edge answers, once delivered" do
    %{topic: t, manager: m} = create("flagon #{System.unique_integer([:positive])}")
    :ok = Polianka.Flags.set(:command_log, t, true, :cmd_flag_store)
    {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"})
    assert_receive {:native, task, _, _, %{"cmd_id" => id}}
    assert id == c["id"]
    send(task, {:reply, {:error, :busy}})
    assert_receive {:native, task2, _, _, %{"cmd_id" => ^id}}, 2000
    send(task2, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, done} = Topic.await_command(t, c["id"], 3000)
    assert done["status"] == "ok"
    refute_receive {:native, _, _, _, _}, 300
    Polianka.Flags.set(:command_log, t, false, :cmd_flag_store)
  end
end
