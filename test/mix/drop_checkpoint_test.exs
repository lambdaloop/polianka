defmodule Mix.Tasks.Polianka.ToolHandler.DropCheckpointTest do
  use ExUnit.Case, async: false
  alias Mix.Tasks.Polianka.ToolHandler.DropCheckpoint
  alias Polianka.EventStore

  @moduletag :tmp_dir
  @store :drop_ckpt_store

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "core.db")
    start_supervised!({EventStore, store_opts(path)}, id: :first)
    :ok = EventStore.checkpoint_put(@store, "__core.tool_handler__", 7, %{old: true})
    :ok = EventStore.checkpoint_put(@store, "__core.tool_handler__.second", 3, %{old: true})
    :ok = EventStore.checkpoint_put(@store, "ckpt2:tp_a", 4, %{keep: true})
    :ok = EventStore.checkpoint_put(@store, "tp_b", 9, %{keep: true})
    # the file is edited directly by the task: the store has to be down
    stop_supervised!(:first)
    prev = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(prev) end)
    %{path: path}
  end

  defp store_opts(path),
    do: [path: path, name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off]

  defp keys(path, dir) do
    start_supervised!({EventStore, store_opts(path)}, id: {:again, dir})
    all = ["__core.tool_handler__", "__core.tool_handler__.second", "ckpt2:tp_a", "tp_b"]
    keys = for k <- all, EventStore.checkpoint_get(@store, k) != nil, do: k
    stop_supervised!({:again, dir})
    keys
  end

  test "dry run lists the handler checkpoints and deletes nothing", %{path: path, tmp_dir: dir} do
    DropCheckpoint.run([path])
    assert_received {:mix_shell, :info, ["__core.tool_handler__ seq=7" <> _]}
    assert_received {:mix_shell, :info, ["2 tool handler checkpoint row(s)"]}
    assert_received {:mix_shell, :info, ["dry run" <> _]}
    assert length(keys(path, dir)) == 4
  end

  test "with --yes-this-is-a-copy only the handler rows go, topic checkpoints stay", %{path: path, tmp_dir: dir} do
    DropCheckpoint.run([path, "--yes-this-is-a-copy"])
    assert_received {:mix_shell, :info, ["deleted 2 row(s)"]}
    assert keys(path, dir) == ["ckpt2:tp_a", "tp_b"]
    # nothing left: a second run is a no-op
    DropCheckpoint.run([path, "--yes-this-is-a-copy"])
    assert_received {:mix_shell, :info, ["0 tool handler checkpoint row(s)"]}
  end

  test "a mistyped path raises and creates no file", %{tmp_dir: dir} do
    missing = Path.join(dir, "typo.db")
    assert_raise Mix.Error, fn -> DropCheckpoint.run([missing, "--yes-this-is-a-copy"]) end
    refute File.exists?(missing)
    assert_raise Mix.Error, fn -> Mix.Tasks.Polianka.Vacuum.run([missing]) end
    refute File.exists?(missing)
  end
end
