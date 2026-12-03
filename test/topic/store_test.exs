defmodule Polianka.Topic.StoreTest do
  # architecture B2: the store port resolves a topic to the core store or to its own topic.db
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.Topic
  alias Polianka.Topic.Store

  @moduletag :tmp_dir

  setup do
    on_exit(fn -> Store.close_file("st_a") end)
    :ok
  end

  defp ev(id, seq),
    do: %{
      "id" => id,
      "topic" => "st_a",
      "seq" => seq,
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{"id" => id}
    }

  test "a topic with no file resolves to the core store" do
    assert Store.name("st_a") == Topic.store_name()
    refute Store.file?("st_a")
    assert Store.name(nil) == Topic.store_name()
  end

  test "put_file and put_core switch one topic only" do
    :ok = Store.put_file("st_a", :other_store)
    assert Store.name("st_a") == :other_store
    assert Store.file?("st_a")
    assert Store.name("st_b") == Topic.store_name()
    :ok = Store.put_core("st_a")
    assert Store.name("st_a") == Topic.store_name()
  end

  test "open_file starts a store on topics/<id>/topic.db that appends and reads", %{tmp_dir: dir} do
    assert {:ok, name} = Store.open_file("st_a", dir)
    assert Store.name("st_a") == name
    assert File.exists?(Store.topic_db_path(dir, "st_a"))

    assert {:ok, _} = EventStore.append(name, "st_a", [ev("x1", 1), ev("x2", 2)], 10_000)
    assert {:ok, rows} = EventStore.read(name, "st_a", 0, 10)
    assert Enum.map(rows, & &1["id"]) == ["x1", "x2"]

    assert :ok = Store.close_file("st_a")
    assert Store.name("st_a") == Topic.store_name()
  end

  test "schema_version is 1" do
    assert Store.schema_version() == 1
  end

  test "per-topic call sites resolve through Store.name, the three cross-topic ones keep the core store" do
    root = Path.expand("../../lib/polianka/topic", __DIR__)

    for f <- ~w(server.ex tables_parity.ex move.ex) do
      refute File.read!(Path.join(root, f)) =~ "Topic.store_name()", "#{f} still bypasses the store port"
    end

    writer = File.read!(Path.join(root, "writer.ex"))
    assert length(Regex.scan(~r/Topic\.store_name\(\)/, writer)) == 3
    assert writer =~ "Store.name("
  end
end
