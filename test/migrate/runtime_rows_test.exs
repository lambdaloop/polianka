defmodule Polianka.Migrate.RuntimeRowsTest do
  # runtime.db is split by topic: a topic takes its own rows and the global ones, nothing is dropped silently
  use ExUnit.Case, async: true

  alias Polianka.EdgeStore
  alias Polianka.Migrate.RuntimeRows

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "snap.db")
    db = EdgeStore.open(path)

    :ok =
      EdgeStore.kv_put_many(db, [
        {"s:m1", %{"topic" => "a", "role" => "manager"}},
        {"s:w1", %{"topic" => "a", "role" => "worker"}},
        {"s:x1", %{"topic" => "c", "role" => "worker"}},
        {"s:loose", %{"role" => "worker"}},
        {"session_index", ["m1", "w1", "x1", "loose"]},
        {"policy", %{"p" => 1}},
        {"runtimes", %{"r" => 2}},
        {"autonomy", %{"a" => 3}},
        {"autonomy:a", %{"level" => 2}},
        {"autonomy_topics", ["a", "c"]},
        {"topic_settings", %{"a" => %{"legacy" => true}, "c" => %{"x" => 1}}},
        {"locks", %{"never" => "copied"}}
      ])

    :ok = EdgeStore.applied_put(db, "ap-a", %{"topic" => "a", "status" => "ok"})
    :ok = EdgeStore.applied_put(db, "ap-nested", %{"cmd" => %{"topic" => "a"}, "status" => "ok"})
    :ok = EdgeStore.applied_put(db, "ap-c", %{"args" => %{"topic" => "c"}, "status" => "ok"})
    :ok = EdgeStore.applied_put(db, "ap-none", %{"status" => "ok"})
    EdgeStore.close(db)
    %{snap: path, dir: dir}
  end

  test "rows with no topic are listed, other topics' rows stay behind", %{snap: snap} do
    scan = RuntimeRows.scan(snap, ["a", "b"])
    assert scan.unassigned == ["loose"]
    assert Map.keys(scan.topics) == ["a", "b"]
    keys = for {k, _} <- scan.topics["a"].pairs, do: k
    assert "s:m1" in keys and "s:w1" in keys and "session_index" in keys
    refute "s:x1" in keys
    assert Enum.sort(for {id, _} <- scan.topics["a"].applied, do: id) == ["ap-a", "ap-nested"]
    assert scan.topics["b"].applied == []
  end

  test "a topic gets its rows and the global rows whole, written the way the runtime reads them", c do
    scan = RuntimeRows.scan(c.snap, ["a", "b"])
    out = Path.join(c.dir, "a")
    assert {:ok, %{sessions: 2, applied: 2}} = RuntimeRows.write(scan.topics["a"], out)

    db = EdgeStore.open(Path.join(out, "runtime.db"))
    assert Enum.sort(EdgeStore.kv_get(db, "session_index")) == ["m1", "w1"]
    assert EdgeStore.kv_get(db, "policy") == %{"p" => 1}
    assert EdgeStore.kv_get(db, "runtimes") == %{"r" => 2}
    assert EdgeStore.kv_get(db, "autonomy") == %{"a" => 3}
    assert EdgeStore.kv_get(db, "autonomy:a") == %{"level" => 2}
    assert EdgeStore.kv_get(db, "autonomy_topics") == ["a"]
    assert EdgeStore.kv_get(db, "topic_settings:a") == %{"legacy" => true}
    assert EdgeStore.kv_get(db, "locks") == nil
    assert EdgeStore.kv_get(db, "s:x1") == nil
    assert %{"status" => "ok"} = EdgeStore.applied_get(db, "ap-a")
    assert EdgeStore.applied_get(db, "ap-c") == nil
    EdgeStore.close(db)
  end

  test "a topic with no rows still gets the global ones and no session index", c do
    scan = RuntimeRows.scan(c.snap, ["b"])
    out = Path.join(c.dir, "b")
    assert {:ok, %{sessions: 0, applied: 0}} = RuntimeRows.write(scan.topics["b"], out)
    db = EdgeStore.open(Path.join(out, "runtime.db"))
    assert EdgeStore.kv_get(db, "session_index") == nil
    assert EdgeStore.kv_get(db, "policy") == %{"p" => 1}
    EdgeStore.close(db)
  end
end
