defmodule Polianka.Topic.InventoryTest do
  # architecture B0: the inventory reads a COPY of core.db read-only and refuses the live store
  use ExUnit.Case, async: false
  alias Exqlite.Sqlite3
  alias Mix.Tasks.Topic.Inventory, as: Task
  alias Polianka.EventStore.Sql
  alias Polianka.Topic.Inventory

  @moduletag :tmp_dir

  defp event(db, id, {topic, seq}, type, ts, payload) do
    Sql.exec!(
      db,
      "INSERT INTO events (id, topic, seq, ts, received_at, type, class, origin, v, payload) VALUES " <>
        "('#{id}', '#{topic}', #{seq}, '#{ts}', '#{ts}', '#{type}', 'fact', 'test', 1, '#{payload}')"
    )
  end

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "copy.db")
    {:ok, db} = Sqlite3.open(path)
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))

    event(db, "e1", {"t_a", 1}, "post.created", "2026-12-01T10:00:00Z", "{}")
    event(db, "e2", {"t_a", 2}, "post.created", "2026-12-01T10:01:00Z", "{\"a\":1}")
    event(db, "e3", {"t_a", 3}, "session.stopped", "2026-12-01T10:02:00Z", "{}")
    event(db, "e4", {"t_b", 1}, "post.created", "2026-12-02T10:00:00Z", "{}")
    event(db, "e5", {"_cmd:e1", 1}, "cmd", "2026-12-02T10:00:00Z", "{}")

    Sql.exec!(db, "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('session', 's1', 't_a', '{}', 1)")
    Sql.exec!(db, "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('session', 's2', 't_a', '{}', 1)")
    Sql.exec!(db, "INSERT INTO checkpoints (topic, seq, term, updated_ms) VALUES ('t_a', 2, x'00', 1)")

    Sql.exec!(
      db,
      "INSERT INTO blobs (sha256, bytes, stored_bytes, origin, created_at) VALUES ('ab', 100, 40, 'test', 'x')"
    )

    Sqlite3.close(db)
    %{path: path}
  end

  test "counts events, head seq, types, entities and blobs per topic", %{path: path} do
    assert {:ok, %{"topics" => topics, "totals" => totals}} = Inventory.collect(path)
    assert Enum.map(topics, & &1["topic"]) == ["_cmd:e1", "t_a", "t_b"]

    a = Enum.find(topics, &(&1["topic"] == "t_a"))

    assert %{"events" => 3, "head_seq" => 3, "first_ts" => "2026-12-01T10:00:00Z", "last_ts" => "2026-12-01T10:02:00Z"} =
             a

    assert a["payload_bytes"] == 2 + 7 + 2
    assert a["top_types"] == [%{"type" => "post.created", "count" => 2}, %{"type" => "session.stopped", "count" => 1}]
    assert a["entities"] == %{"session" => 2}
    assert a["checkpoint_seq"] == 2

    assert %{"topics" => 3, "user_topics" => 2, "events" => 5, "blobs" => 1, "blob_bytes" => 100} = totals
  end

  test "render prints one line per topic and the totals", %{path: path} do
    {:ok, inv} = Inventory.collect(path)
    text = Inventory.render(inv)
    assert text =~ ~r/^t_a\s+events=3\s+head=3/m
    assert text =~ "totals: "
  end

  test "the file is opened read-only: the copy is byte for byte the same afterwards", %{path: path} do
    before = File.read!(path)
    {:ok, _} = Inventory.collect(path)
    assert File.read!(path) == before
  end

  test "the live core.db is refused, also through a symlink", %{path: path, tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.cp!(path, Path.join(data, "core.db"))
    link = Path.join(dir, "link.db")
    File.ln_s!(Path.join(data, "core.db"), link)

    prev = System.get_env("POLIANKA_DATA")
    System.put_env("POLIANKA_DATA", data)
    on_exit(fn -> if prev, do: System.put_env("POLIANKA_DATA", prev), else: System.delete_env("POLIANKA_DATA") end)

    assert {:error, {:live_store, _}} = Inventory.collect(Path.join(data, "core.db"))
    assert {:error, {:live_store, _}} = Inventory.collect(link)
    assert {:ok, _} = Inventory.collect(path)
  end

  test "a missing file is an error, not a created empty database", %{tmp_dir: dir} do
    missing = Path.join(dir, "nope.db")
    assert {:error, {:not_a_file, ^missing}} = Inventory.collect(missing)
    refute File.exists?(missing)
  end

  test "the mix task prints the inventory, as json with --json", %{path: path} do
    prev = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(prev) end)

    Task.run([path])
    assert_received {:mix_shell, :info, [text]}
    assert text =~ "t_a"

    Task.run([path, "--json"])
    assert_received {:mix_shell, :info, [json]}
    assert %{"totals" => %{"events" => 5}} = JSON.decode!(json)
  end
end
