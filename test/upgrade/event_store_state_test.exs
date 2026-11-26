defmodule Polianka.Upgrade.EventStoreStateTest do
  use ExUnit.Case, async: true

  alias Polianka.EventStore
  alias Polianka.EventStore.{Migrate, State}

  # a vsn 3 process state: the State struct with the flat backup_*, disk_* and segment_* keys
  defp v3_state do
    flat = %{
      vsn: 3,
      name: :s,
      path: "/tmp/x.db",
      dir: "/tmp",
      segments_dir: "/tmp/seg",
      backups_dir: "/tmp/bk",
      blobs_dir: "/tmp/blobs",
      stale_ms: 1,
      heartbeat_ms: 2,
      segment_ms: 3_000,
      disk_ms: 4_000,
      backup_hour: 5,
      backup_hours: [1, 2],
      backup_day: {~D[2026-01-01], 3},
      backup_retry: 2,
      df: &__MODULE__.df/1,
      free_pct: %{pct: 40},
      disk_task: nil,
      disk: :low,
      seg: %{last: 7, task: nil, waiters: [:w]},
      backup: nil,
      phase: :ready,
      mode: :full
    }

    flat |> Map.put(:__struct__, State) |> Map.merge(%{pool: nil, db: nil})
  end

  def df(_), do: {:ok, %{size: 1, avail: 1}}

  test "a flat vsn 3 state nests the backup, disk and segment settings" do
    st = Migrate.state(v3_state())
    assert %State{vsn: 4} = st
    assert EventStore.vsn() == 4
    assert st.backups == %{dir: "/tmp/bk", hour: 5, hours: [1, 2], day: {~D[2026-01-01], 3}, retry: 2}
    assert %{mode: :low, ms: 4_000, free_pct: %{pct: 40}, task: nil, df: df} = st.disk
    assert is_function(df, 1)
    assert st.seg == %{last: 7, task: nil, waiters: [:w], dir: "/tmp/seg", ms: 3_000}
    assert {st.phase, st.mode, st.path} == {:ready, :full, "/tmp/x.db"}
    refute Map.has_key?(st, :disk_ms)
    assert EventStore.backup_hours(st) == [1, 2]
  end

  test "a vsn 2 plain map migrates to the nested struct with defaults" do
    old = %{
      vsn: 2,
      name: :s,
      path: "/tmp/x.db",
      dir: "/tmp",
      phase: :ready,
      pending: [],
      fenced: false,
      stmts: %{},
      queue: [],
      qn: 0,
      flush: false,
      seqs: %{},
      mode: :ok,
      disk: :ok,
      seg: %{last: 0, task: nil, waiters: []},
      backup: nil,
      backup_day: nil,
      pool: nil,
      db: nil
    }

    st = Migrate.state(old)
    assert %State{vsn: 4, disk: %{mode: :ok, ms: 60_000}, backups: %{retry: 0, day: nil}} = st
    assert %{last: 0, ms: 60_000} = st.seg
  end

  test "the current state passes through unchanged" do
    st = Migrate.state(v3_state())
    assert Migrate.state(st) == st
  end

  test "code_change/3 on a vsn 3 state gives the vsn 4 struct" do
    assert {:ok, %State{vsn: 4, backups: %{hour: 5}}} =
             EventStore.code_change(3, v3_state(), nil)
  end
end
