defmodule Polianka.EventStore.CompactionTest do
  use ExUnit.Case, async: false
  alias Polianka.{Compaction, EventStore, Flags}
  alias Polianka.EventStore.Compact

  @moduletag :tmp_dir

  defp start(dir) do
    {:ok, pid} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)

    pid
  end

  defp snap(node, i), do: %{"type" => "node.snapshot", "node" => node, "payload" => %{"i" => i}}
  defp other, do: %{"type" => "a.x", "payload" => %{}}

  defp count(s, type) do
    {:ok, [[n]]} = EventStore.pool_read(s, "SELECT count(*) FROM events WHERE type = ?1", [type], 5_000)
    n
  end

  defp setup_store(dir) do
    s = start(dir)
    {:ok, _} = EventStore.append(s, "t", Enum.map(1..5, &snap("n1", &1)))
    {:ok, _} = EventStore.append(s, "t", Enum.map(1..3, &snap("n2", &1)) ++ [other()])
    :ok = EventStore.checkpoint_put(s, "t", 7, %{})
    {:ok, _} = EventStore.export_segments(s)
    {:ok, _} = EventStore.append(s, "t", [snap("n1", 6)])
    {s, EventStore.info(s).segments_dir}
  end

  test "registry names node.snapshot keyed by node" do
    assert Polianka.Protocol.Supersedes.key("node.snapshot") == :node
  end

  test "dry run counts but deletes nothing", %{tmp_dir: dir} do
    {s, seg} = setup_store(dir)
    assert %{dry_run: true, candidates: 6, deleted: 0} = Compaction.run(s, seg, false)
    assert count(s, "node.snapshot") == 9
  end

  test "apply deletes only exported, below-checkpoint, superseded rows", %{tmp_dir: dir} do
    {s, seg} = setup_store(dir)
    assert %{dry_run: false, candidates: 6, deleted: 6} = Compaction.run(s, seg, true)
    assert count(s, "node.snapshot") == 3
    assert count(s, "a.x") == 1
    # a second pass finds nothing
    assert %{candidates: 0, deleted: 0} = Compaction.run(s, seg, true)
  end

  test "the writer re-checks the guards on a stale or wrong plan", %{tmp_dir: dir} do
    {s, _seg} = setup_store(dir)
    {:ok, rows} = EventStore.pool_read(s, "SELECT rowid, seq, type FROM events ORDER BY rowid", [], 5_000)
    # every rowid, including the unexported one, the checkpoint-seq one, the latest per node and the other type
    assert {:ok, 6} = EventStore.delete_superseded(s, Enum.map(rows, &hd/1))
    assert count(s, "node.snapshot") == 3
    assert count(s, "a.x") == 1
  end

  test "nothing is deleted without segment coverage", %{tmp_dir: dir} do
    {s, _} = setup_store(dir)
    assert Compact.covered(Path.join(dir, "nowhere")) == nil
    read = fn sql, params -> EventStore.pool_read(s, sql, params, 5_000) end
    assert {:ok, []} = Compact.plan(read, nil)
  end

  test "flag defaults to dry run" do
    :persistent_term.put({Flags, :compaction}, %{default: false, topics: MapSet.new()})
    refute Flags.on?("core", :compaction)
  end
end
