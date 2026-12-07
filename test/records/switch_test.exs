defmodule Polianka.Records.SwitchTest do
  use ExUnit.Case, async: true

  alias Polianka.Records.{Store, Switch}

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    %{store: {:conn, db}}
  end

  defp rollback(on), do: Polianka.Config.put_test(:records_rollback, on)

  test "no record means old", %{store: s} do
    assert Switch.mode(s, "watch", "t1") == "old"
    assert Switch.old?(s, "watch", "t1")
    refute Switch.shadow?(s, "watch", "t1") or Switch.new?(s, "watch", "t1")
  end

  test "set stores a wanted switch record per kind and topic", %{store: s} do
    assert {:ok, r} = Switch.set(s, "lili", "watch", "t1", "shadow")
    assert %{kind: "switch", id: "watch:t1", topic: "t1", owner: "node:t1", data: %{"mode" => "shadow"}} = r
    assert Switch.shadow?(s, "watch", "t1")
    assert Switch.old?(s, "watch", "t2")
    assert Switch.old?(s, "message", "t1")

    assert {:ok, :unchanged} = Switch.set(s, "hub", "watch", "t1", "shadow")
    assert {:ok, %{version: 2}} = Switch.set(s, "manager:s1", "watch", "t1", "new")
    assert Switch.new?(s, "watch", "t1")
    assert Switch.table(s) == %{"t1" => %{"watch" => "new"}}
    assert Switch.table(s, "t2") == %{}
  end

  test "set refuses bad modes, unknown kinds and non-deciders", %{store: s} do
    assert {:error, :bad_mode} = Switch.set(s, "lili", "watch", "t1", "sideways")
    assert {:error, {:unknown_kind, "nope"}} = Switch.set(s, "lili", "nope", "t1", "new")
    assert {:error, {0, :not_decider}} = Switch.set(s, "node:t1", "watch", "t1", "new")
    assert Switch.old?(s, "watch", "t1")
  end

  test "the topic's node writes seen once it runs the mode", %{store: s} do
    assert {:ok, :no_switch} = Switch.applied(s, "watch", "t1")
    {:ok, _} = Switch.set(s, "lili", "watch", "t1", "shadow")
    refute Switch.applied?(s, "watch", "t1")
    assert {:ok, %{seen_version: 1, data: %{"mode" => "shadow"}}} = Switch.applied(s, "watch", "t1")
    assert Switch.applied?(s, "watch", "t1")

    {:ok, _} = Switch.set(s, "lili", "watch", "t1", "new")
    refute Switch.applied?(s, "watch", "t1")
    assert {:ok, %{seen_version: 2}} = Switch.applied(s, "watch", "t1", "flipped")
    assert Switch.applied?(s, "watch", "t1")
  end

  test "an ending switch record means old", %{store: s} do
    {:ok, _} = Switch.set(s, "lili", "watch", "t1", "new")
    {:ok, _} = Store.finish(s, "lili", "switch", "watch:t1", "retired")
    assert Switch.old?(s, "watch", "t1")
    assert Switch.stored_mode(s, "watch", "t1") == "old"
  end

  test "the rollback flag forces old everywhere without touching the records", %{store: s} do
    {:ok, _} = Switch.set(s, "lili", "watch", "t1", "new")
    {:ok, _} = Switch.set(s, "lili", "message", "t2", "shadow")
    rollback(true)
    assert Switch.rollback?()
    assert Switch.old?(s, "watch", "t1") and Switch.old?(s, "message", "t2")
    assert Switch.stored_mode(s, "watch", "t1") == "new"
    rollback(false)
    assert Switch.new?(s, "watch", "t1")
  end

  test "hello capabilities: records/1 plus one per kind" do
    caps = Switch.caps()
    assert "records/1" in caps
    assert "records/1:watch" in caps
    assert length(caps) == length(Polianka.Records.Kinds.names()) + 1

    assert Switch.topic_ready?(caps)
    refute Switch.topic_ready?(nil)
    refute Switch.topic_ready?(["jcode/1"])
    assert Switch.topic_ready?(caps, "watch")
    refute Switch.topic_ready?(["records/1"], "watch")
    refute Switch.topic_ready?(["records/1:watch"], "watch")
  end

  test "a link runs new only when the peer reads the kind", %{store: s} do
    {:ok, _} = Switch.set(s, "lili", "watch", "t1", "new")
    {:ok, _} = Switch.set(s, "lili", "message", "t1", "shadow")
    assert Switch.link_mode(s, "watch", "t1", Switch.caps()) == "new"
    assert Switch.link_mode(s, "watch", "t1", ["records/1", "records/1:message"]) == "old"
    assert Switch.link_mode(s, "watch", "t1", nil) == "old"
    assert Switch.link_mode(s, "message", "t1", nil) == "shadow"
    assert Switch.link_mode(s, "spawn", "t1", Switch.caps()) == "old"
  end
end
