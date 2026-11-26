defmodule Polianka.EventStore.FsyncTimeoutTest do
  # app env is global: run alone
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.EventStore.Fsync

  setup do
    dir = Path.join(System.tmp_dir!(), "pe_fsync_#{System.unique_integer([:positive])}_#{System.pid()}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      Application.delete_env(:polianka, :fsync_dir_ms)
      Application.delete_env(:polianka, :test_fsync_sync_bin)
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  test "a directory sync works", %{dir: dir} do
    assert :ok = Fsync.write_atomic(Path.join(dir, "f"), "x")
    assert File.read!(Path.join(dir, "f")) == "x"
  end

  test "the default directory sync is in-process (no sync subprocess) and reports a missing directory", %{dir: dir} do
    assert Application.get_env(:polianka, :test_fsync_sync_bin) == nil
    assert :ok = Fsync.sync_dir(dir)
    assert :ok = Fsync.sync_dirs([dir, Path.dirname(dir)])
    missing = Path.join(dir, "nope")
    log = capture_log(fn -> assert {:error, {:sync_dir, [^missing], :enoent}} = Fsync.sync_dir(missing) end)
    assert log =~ "directory sync failed"
  end

  test "a hung sync times out and is reported, not waited on forever (audit R2)", %{dir: dir} do
    hang = Path.join(dir, "hang")
    File.write!(hang, "#!/bin/sh\nexec sleep 60\n")
    File.chmod!(hang, 0o755)
    Application.put_env(:polianka, :test_fsync_sync_bin, hang)
    Application.put_env(:polianka, :fsync_dir_ms, 200)
    t0 = System.monotonic_time(:millisecond)

    log = capture_log(fn -> assert {:error, {:sync_dir, [^dir], :timeout}} = Fsync.sync_dir(dir) end)

    assert System.monotonic_time(:millisecond) - t0 < 10_000
    assert log =~ "directory sync failed"
  end

  test "a failing sync is reported with its exit status", %{dir: dir} do
    bad = Path.join(dir, "bad")
    File.write!(bad, "#!/bin/sh\necho nope; exit 3\n")
    File.chmod!(bad, 0o755)
    Application.put_env(:polianka, :test_fsync_sync_bin, bad)
    log = capture_log(fn -> assert {:error, {:sync_dir, _, 3, "nope"}} = Fsync.sync_dir(dir) end)
    assert log =~ "directory sync failed"
  end
end
