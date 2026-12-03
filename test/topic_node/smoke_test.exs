defmodule Polianka.TopicNode.SmokeTest do
  # B3a, failure-audit W2/W3: the smoke boot reads topic.db and changes nothing in it or beside it
  use ExUnit.Case, async: false
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql
  alias Polianka.TopicNode
  alias Polianka.TopicNode.{Boot, Paths}

  # local disk, short path: ExUnit's tmp_dir sits in the repo (NFS here), which a topic node refuses
  setup do
    dir = Path.join(System.tmp_dir!(), "pe-tn-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, tmp_dir: dir}
  end

  defp digest(dir) do
    for f <- Path.wildcard(Path.join(dir, "**/*"), match_dot: true), File.regular?(f), into: %{} do
      {Path.relative_to(f, dir), :crypto.hash(:sha256, File.read!(f))}
    end
  end

  setup %{tmp_dir: dir} do
    id = "tsm"
    p = Paths.layout(dir, id)
    File.mkdir_p!(p.dir)
    {:ok, db} = Sqlite3.open(p.topic_db)
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))

    for seq <- 1..3 do
      Sql.exec!(
        db,
        "INSERT INTO events (id, topic, seq, ts, received_at, type, class, origin, v, payload) VALUES " <>
          "('e#{seq}', '#{id}', #{seq}, '2026-12-01T10:00:00Z', '2026-12-01T10:00:00Z', 'post.created', 'fact', 'test', 1, '{}')"
      )
    end

    Sql.exec!(db, "INSERT INTO meta (k, v) VALUES ('schema_version', '1'), ('hub_acked_seq', '2')")
    Sqlite3.close(db)
    {:ok, id: id, p: p, cfg: Boot.config(id: id, topics_dir: dir, mode: :smoke, halt: false)}
  end

  test "smoke reads head and acked seq and writes only smoke/result.json", %{p: p, cfg: cfg, tmp_dir: dir} do
    before = digest(dir)
    assert {:ok, res} = Boot.smoke(cfg, p)
    assert %{"head_seq" => 3, "acked_seq" => 2, "schema_version" => 1, "mode" => "smoke"} = res

    after_ = digest(dir)
    assert Map.keys(after_) -- Map.keys(before) == ["tsm/smoke/result.json"]
    # topic.db is byte for byte what it was, and no -wal/-shm file appeared
    assert after_["tsm/topic.db"] == before["tsm/topic.db"]
    assert JSON.decode!(File.read!(Path.join(p.smoke, "result.json"))) == res
  end

  test "the smoke node starts no store and no session, writes the result and stops", %{cfg: cfg, p: p, tmp_dir: dir} do
    me = self()
    cfg = Keyword.put(cfg, :stop_fun, fn code -> send(me, {:stopped, code}) end)
    before = digest(dir)

    start_supervised!({TopicNode, Keyword.put(cfg, :name, :smoke_node)})
    assert_receive {:stopped, 0}, 5_000
    assert File.regular?(Path.join(p.smoke, "result.json"))
    refute Polianka.Topic.Store.file?("tsm")
    assert digest(dir)["tsm/topic.db"] == before["tsm/topic.db"]
    assert Map.keys(digest(dir)) -- Map.keys(before) == ["tsm/smoke/result.json"]
  end

  test "smoke on a topic without topic.db fails and creates nothing", %{tmp_dir: dir} do
    cfg = Boot.config(id: "none", topics_dir: dir, mode: :smoke, halt: false)
    assert {:error, {:no_topic_db, _}} = Boot.smoke(cfg, Paths.layout(dir, "none"))
    refute File.exists?(Path.join(dir, "none"))
  end
end
