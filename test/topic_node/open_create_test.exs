defmodule Polianka.TopicNode.OpenCreateTest do
  # B5b: a topic node creates exactly one topic, its own: the id the launcher gave it, once, with the manager's spawn
  # handed to the node's own runtime
  use ExUnit.Case, async: false
  alias Polianka.Topic
  alias Polianka.TopicNode.OpenApi

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_open_create_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :open_create_store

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

    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, old) end)
    :ok
  end

  setup do
    id = "proj-#{System.unique_integer([:positive])}"
    old = Application.get_env(:polianka, :topic_node)
    Application.put_env(:polianka, :topic_node, id: id, edge: "ws1")

    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :topic_node, old), else: Application.delete_env(:polianka, :topic_node)
    end)

    me = self()
    spawn = fn e, key, cmd -> send(me, {:spawn, e, key, cmd}) && {:ok, "accepted"} end
    {:ok, id: id, spawn: spawn}
  end

  test "creates the node's own topic under the launcher's id and spawns the manager there", c do
    assert {:ok, %{topic: topic, manager: m}} =
             OpenApi.create("proj",
               cwd: "/w",
               slug: "proj",
               explicit: true,
               sessions_fun: fn -> [] end,
               command: c.spawn
             )

    assert topic == c.id

    assert_receive {:spawn, "ws1", "spawn:" <> ^m,
                    %{
                      "op" => "spawn",
                      "role" => "manager",
                      "topic" => ^topic,
                      "cwd" => "/w",
                      "slug" => "proj",
                      "explicit" => true
                    }}

    {:ok, rows} = Topic.rows(topic, "sessions")
    assert Enum.any?(rows, &(&1["id"] == m))
  end

  test "refuses a second creation once a session of the topic exists", c do
    held = fn -> [%{"id" => "s1", "topic" => c.id}] end
    assert {:error, text} = OpenApi.create("again", sessions_fun: held, command: c.spawn)
    assert text =~ "already holds topic #{c.id}"
    refute_received {:spawn, _, _, _}
  end

  test "a node with no topic id creates nothing", c do
    Application.put_env(:polianka, :topic_node, edge: "ws1")
    assert {:error, text} = OpenApi.create("x", sessions_fun: fn -> [] end, command: c.spawn)
    assert text =~ "no topic id"
  end

  test "a refused spawn is an error, not a created topic", c do
    refuse = fn _e, _k, _cmd -> {:error, "spawn refused"} end
    assert {:error, "spawn refused"} = OpenApi.create("proj", sessions_fun: fn -> [] end, command: refuse)
  end
end
