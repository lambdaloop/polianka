defmodule Polianka.Topic.StoreTopicTest do
  # architecture B2: a topic server reads its events from its own topic.db once the port routes it there
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Topic}
  alias Polianka.Topic.Store
  alias PoliankaWeb.Fixtures

  @topic "t_store_port"

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_store_port")
    :persistent_term.erase({Topic, :starts, @topic})
    on_exit(fn -> stop_topic() end)
    {:ok, dir: dir}
  end

  defp stop_topic do
    with pid when is_pid(pid) <- Topic.whereis(@topic) do
      try do
        GenServer.stop(pid, :normal, 10_000)
      catch
        :exit, _ -> :ok
      end

      Polianka.TestWait.until(fn -> Topic.whereis(@topic) == nil end, 5_000)
    end

    Store.close_file(@topic)
  end

  defp ev(id, seq) do
    %{
      "id" => id,
      "topic" => @topic,
      "seq" => seq,
      "node" => "n1",
      "ts" => "2026-12-01T10:00:0#{seq}Z",
      "type" => "post.created",
      "class" => "fact",
      "origin" => "test",
      "v" => 1,
      "payload" => %{"id" => id, "body" => "hello"}
    }
  end

  test "the topic server is built on the file store, the core store holds none of its events", %{dir: dir} do
    {:ok, name} = Store.open_file(@topic, dir)
    assert {:ok, _} = EventStore.append(name, @topic, [ev("f1", 1), ev("f2", 2)], 10_000)
    assert {:ok, []} = EventStore.read(Topic.store_name(), @topic, 0, 10)

    assert {:ok, _} = Topic.ensure_started(@topic)
    assert {:ok, _} = Topic.projection_state(@topic)
    assert Topic.whereis(@topic)
    assert :sys.get_state(Topic.whereis(@topic)).store_name == name
  end
end
