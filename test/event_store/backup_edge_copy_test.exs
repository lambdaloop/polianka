defmodule Polianka.EventStore.BackupEdgeCopyTest do
  @moduledoc """
  The edge_state.db copy that rides along with a core.db backup is a VACUUM INTO inside `Persist.Db` and can take
  seconds. It runs in the verify task, so the core.db writer keeps answering appends meanwhile.

  Sync: it suspends the shared `Persist.Db` for a moment.
  """
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.Persist.Db

  @moduletag :tmp_dir

  test "appends are not blocked while Persist.Db is slow to copy edge_state.db", %{tmp_dir: dir} do
    bdir = Path.join(dir, "bk")

    {:ok, s} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        backup_dir: bdir,
        lock_wait: 2_000
      )

    :ok = EventStore.await_ready(s, 10_000)
    {:ok, _} = EventStore.append(s, "t", [%{"type" => "a.x", "payload" => %{}}])

    db = Process.whereis(Db)
    :ok = :sys.suspend(db)

    backup =
      try do
        backup = Task.async(fn -> EventStore.backup_now(s) end)
        # the copy request is queued at the suspended Persist.Db
        Polianka.TestWait.until(fn ->
          {:messages, msgs} = Process.info(db, :messages)
          Enum.any?(msgs, &match?({:"$gen_call", _, {:snapshot, _}}, &1))
        end)

        append = Task.async(fn -> EventStore.append(s, "t", [%{"type" => "a.y", "payload" => %{}}]) end)
        assert {:ok, {:ok, _}} = Task.yield(append, 1_000) || Task.shutdown(append, :brutal_kill)
        assert Task.yield(backup, 0) == nil
        backup
      after
        :ok = :sys.resume(db)
      end

    assert {:ok, %{file: file}} = Task.await(backup, 10_000)
    assert File.exists?(Path.join(Path.dirname(file), "edge_state.db"))
  end
end
