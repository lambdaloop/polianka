defmodule Polianka.Core.CoreWatchTest do
  # The edge core is supervised, so a crash costs only a restart. CoreWatch records each exit with its reason and
  # the core's last mailbox length, then records how long the core was absent once the supervisor brought it back.
  use ExUnit.Case, async: false

  alias Polianka.Core.CoreWatch
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  @core :core_watch_test_core

  setup do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe_core_watch")
    store = :core_watch_test_store

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    {:ok, _sup} = Supervisor.start_link([{Core, name: @core, store: store}], strategy: :one_for_one)
    me = self()

    note = fn kind, ms, meta ->
      send(me, {:note, kind, ms, meta})
      :ok
    end

    start_supervised!(
      {CoreWatch, name: :core_watch_test_watch, core: @core, note: note},
      id: :core_watch_test_watch
    )

    on_exit(fn -> File.rm_rf(dir) end)
    :ok
  end

  test "a killed core is logged with its exit reason and its last mailbox length" do
    pid = Process.whereis(@core)
    Process.exit(pid, :kill)

    assert_receive {:note, :edge_core_exit, _, %{"reason" => ":killed", "mailbox_last" => mb}}, 2_000
    assert is_integer(mb)
    assert_receive {:note, :edge_core_back, gap_ms, %{"restarts" => 1}}, 2_000
    assert is_number(gap_ms) and gap_ms >= 0
    assert Process.whereis(@core) != pid
  end

  test "a core that stays up writes no exit note" do
    refute_receive {:note, :edge_core_exit, _, _}, 300
  end
end
