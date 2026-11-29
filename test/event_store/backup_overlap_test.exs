defmodule Polianka.EventStore.BackupOverlapTest do
  use ExUnit.Case, async: true

  alias Polianka.EventStore
  alias Polianka.EventStore.Backup

  @moduletag :tmp_dir

  defp start(dir) do
    opts = [
      path: Path.join(dir, "core.db"),
      name: nil,
      segment_ms: nil,
      disk_ms: nil,
      backup_hour: nil,
      lock_wait: 2_000
    ]

    {:ok, pid} = EventStore.start_link(opts)
    pid
  end

  defp ev(i), do: %{"type" => "a.x", "payload" => %{"i" => i}}

  test "B136 a copy that holds more events than main (compaction ran meanwhile) is complete" do
    assert Backup.copy_complete(10, 10) == :ok
    assert Backup.copy_complete(12, 10) == :ok
    assert {:error, {:copy_incomplete, 8, 10}} = Backup.copy_complete(8, 10)
    # note q: enough events but a stale tail (last row older than main's) is not complete
    assert Backup.copy_complete(10, 10, 50, 50) == :ok
    assert Backup.copy_complete(12, 10, 60, 50) == :ok
    assert {:error, {:copy_incomplete, 10, 10, 40, 50}} = Backup.copy_complete(10, 10, 40, 50)
  end

  test "B136 a backup verifies when superseded rows are deleted after they were copied", %{tmp_dir: dir} do
    s = start(dir)
    for i <- 1..20, do: {:ok, _} = EventStore.append(s, "t", Enum.map(1..1000, &ev(i * 1000 + &1)))
    task = Task.async(fn -> EventStore.backup_now(s) end)

    Polianka.TestWait.until(fn ->
      case :sys.get_state(s).backup do
        %{last: last} when last >= 4000 -> true
        nil -> true
        _ -> false
      end
    end)

    EventStore.delete_superseded(s, Enum.to_list(1..2000))
    assert {:ok, %{verified: true, events: n}} = Task.await(task, 60_000)
    assert n >= 18_000
  end
end
