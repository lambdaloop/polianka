defmodule Polianka.EventStore.LockHoldersTest do
  use ExUnit.Case, async: true
  alias Polianka.EventStore.LockHolders

  @moduletag :tmp_dir

  # A fake /proc: one dir per pid with cmdline (NUL separated), stat and status, plus uptime.
  defp fake_proc(dir, procs) do
    proc = Path.join(dir, "proc")
    File.mkdir_p!(proc)
    File.write!(Path.join(proc, "uptime"), "100000.00 1.00\n")

    for {pid, ppid, argv, start_ticks} <- procs do
      d = Path.join(proc, to_string(pid))
      File.mkdir_p!(d)
      File.write!(Path.join(d, "cmdline"), Enum.join(argv, <<0>>) <> <<0>>)
      rest = Enum.join(["S", ppid] ++ List.duplicate("0", 17) ++ [start_ticks, "0"], " ")
      File.write!(Path.join(d, "stat"), "#{pid} (#{Path.basename(hd(argv))} x)) #{rest}\n")
      File.write!(Path.join(d, "status"), "Name:\tx\nUid:\t1000\t1000\t1000\t1000\n")
    end

    proc
  end

  # wide: the 64-bit file id NFS prints in /proc/locks (File.Stat only has its low 32 bits)
  defp lock_line(n, pid, path, wide \\ false) do
    %File.Stat{inode: ino, major_device: dev} = File.stat!(path)
    import Bitwise
    ino = if wide, do: 1 <<< 40 ||| ino, else: ino
    ma = (dev >>> 8 &&& 0xFFF) ||| (dev >>> 32 &&& bnot(0xFFF))
    mi = (dev &&& 0xFF) ||| (dev >>> 12 &&& bnot(0xFF))
    hex = &(&1 |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0"))
    "#{n}: POSIX  ADVISORY  READ #{pid} #{hex.(ma)}:#{hex.(mi)}:#{ino} 1073741826 1073742335"
  end

  test "names each holder of the file with its command, age, parent and class", %{tmp_dir: dir} do
    db = Path.join(dir, "topic.db")
    other = Path.join(dir, "other.db")
    File.write!(db, "x")
    File.write!(other, "x")

    kernel = ["/tmp/.venv/bin/python", "-u", "/tmp/.cache/jcode/ipython/ipython_driver.py"]

    proc =
      fake_proc(dir, [
        {2_983_098, 2_980_673, kernel, to_string((100_000 - 50_520) * 100)},
        {2_980_673, 1, ["uv", "run", "python"], "0"},
        {11, 1, ["/usr/bin/sqlite3", db], to_string(99_990 * 100)},
        {12, 1, ["python3", "/repo/scripts/ask_census.py"], "0"},
        {13, 1, ["/rel/erts-15/bin/beam.smp", "--", "-root", "/x/polianka-elixir/var/releases/current"], "0"},
        {14, 1, ["/home/u/.jcode/builds/current/jcode", "serve"], "0"},
        {15, 1, ["python3", "/home/u/notebook.py"], "0"},
        {16, 1, ["python3", "-c", "x"], "0"}
      ])

    locks =
      Enum.join(
        [
          lock_line(1, 2_983_098, db),
          "1: -> POSIX  ADVISORY  WRITE 99 #{String.split(lock_line(1, 2_983_098, db)) |> Enum.at(5)} 0 EOF",
          lock_line(2, 2_983_098, db),
          lock_line(3, 11, db),
          lock_line(4, 12, db),
          lock_line(5, 13, db),
          lock_line(6, 14, db),
          lock_line(7, 15, db),
          lock_line(8, 16, other),
          lock_line(9, 77, db)
        ],
        "\n"
      )

    hs = LockHolders.holders(db, locks: locks, proc: proc, self: 77)
    assert Enum.map(hs, & &1.pid) == [2_983_098, 11, 12, 13, 14, 15]
    assert Enum.map(hs, &LockHolders.classify/1) == [:stray, :stray, :stray, :node, :jcode, :other]

    [k | _] = hs
    assert k.ppid == 2_980_673 and k.uid == 1000 and k.age_s == 50_520
    line = LockHolders.describe(k)
    assert line =~ "pid 2983098 (python -u ipython_driver.py, up 14h02m, parent 2980673 uv run python)"
    assert line =~ "parent 2980673 uv run python"
    assert line =~ "an agent ipython kernel; stop it with: kill 2983098"
    assert LockHolders.describe(Enum.at(hs, 1)) =~ "a sqlite3 shell; stop it with: kill 11"
    assert LockHolders.describe(Enum.at(hs, 4)) =~ "a live jcode, not stopped"
    assert LockHolders.describe(Enum.at(hs, 5)) =~ "not ours to stop"
    assert LockHolders.holders(Path.join(dir, "missing.db"), locks: locks, proc: proc) == :unknown
    assert LockHolders.holders(db, proc: Path.join(dir, "noproc")) == :unknown
  end

  test "stop refuses holders that are not a stray of ours", %{tmp_dir: dir} do
    proc = fake_proc(dir, [{5, 1, ["python3", "/home/u/notebook.py"], "0"}, {6, 1, ["python3", "x"], "0"}])
    h = %{pid: 5, uid: 1000, ppid: 1, cmd: "python3 /home/u/notebook.py", parent_cmd: "", age_s: 1, type: "POSIX"}
    assert LockHolders.stop(h, proc: proc, self: 6) == {:error, :not_a_stray}
    stray = %{h | cmd: "sqlite3 x.db", uid: 2000}
    assert LockHolders.stop(stray, proc: proc, self: 6) == {:error, :other_user}
  end

  test "a lock printed with a 64-bit file id is found on the file, and another file's is not", %{tmp_dir: dir} do
    db = Path.join(dir, "topic.db")
    other = Path.join(dir, "other.db")
    File.write!(db, "x")
    File.write!(other, "x")
    proc = fake_proc(dir, [{2_983_098, 1, ["python3", "/home/u/kernel.py"], "0"}])

    wide = lock_line(1, 2_983_098, db, true)
    assert [h] = LockHolders.holders(db, locks: wide, proc: proc, self: 77)
    assert h.pid == 2_983_098
    assert LockHolders.holders(db, locks: lock_line(1, 2_983_098, db), proc: proc, self: 77) == [h]
    assert LockHolders.holders(db, locks: lock_line(1, 16, other, true), proc: proc, self: 77) == []
  end

  @holder """
  import fcntl, os, sys, time
  fd = os.open(sys.argv[1], os.O_RDWR)
  fcntl.lockf(fd, fcntl.LOCK_SH, 510, 1073741826)
  print("ready", flush=True)
  time.sleep(60)
  """

  test "a real child holding a read lock is found, classed as a stray and stopped", %{tmp_dir: dir} do
    py = System.find_executable("python3") || flunk("python3 needed")
    file = Path.join(dir, "topic.db")
    File.write!(file, :binary.copy("x", 4096))
    script = Path.join(dir, "ipython_driver.py")
    File.write!(script, @holder)
    port = Port.open({:spawn_executable, py}, [:binary, :exit_status, args: [script, file]])
    assert_receive {^port, {:data, "ready" <> _}}, 10_000
    {:os_pid, os_pid} = Port.info(port, :os_pid)

    assert [h] = LockHolders.holders(file)
    assert h.pid == os_pid
    assert LockHolders.classify(h) == :stray
    assert LockHolders.describe(h) =~ "ipython_driver.py"
    assert LockHolders.stop(h, path: file) == :stopped
    assert_receive {^port, {:exit_status, _}}, 5_000
    assert LockHolders.holders(file) == []
  end
end
