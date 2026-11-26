defmodule Polianka.EventStore.BackupCopiesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Polianka.EventStore
  alias Polianka.EventStore.Backup

  @moduletag :tmp_dir
  @now ~N[2026-03-20 12:00:00]

  defp copy(ndt, manual \\ false) do
    stamp = Calendar.strftime(ndt, "%Y%m%d%H%M")
    Backup.parse("core-#{stamp}#{if manual, do: "-manual", else: ""}.db.zst")
  end

  defp start(dir, extra) do
    {:ok, pid} =
      EventStore.start_link(
        Keyword.merge(
          [
            path: Path.join(dir, "core.db"),
            name: nil,
            segment_ms: nil,
            disk_ms: nil,
            backup_hour: nil,
            lock_wait: 2_000
          ],
          extra
        )
      )

    :ok = EventStore.await_ready(pid, 10_000)
    pid
  end

  test "parse reads stamp, tag and extension; other names are not copies" do
    assert %{manual: false, zst: true, stamp: ~N[2026-03-20 03:25:00]} = Backup.parse("core-202603200325.db.zst")
    assert %{manual: true, zst: true} = Backup.parse("core-202603200325-manual.db.zst")
    assert %{zst: false} = Backup.parse("core-202603200325.db")
    assert Backup.parse("core-202603200325.db.tmp") == nil
    assert Backup.parse("core-202603200325.db.zst.corrupt") == nil
    assert Backup.parse("core-20260320.db") == nil
  end

  test "five same-day copies keep only the newest 2 and that day's pick; older days keep one each" do
    day = fn d, hours ->
      for h <- hours, do: copy(NaiveDateTime.new!(Date.add(~D[2026-03-20], -d), Time.new!(h, 0, 0)))
    end

    all =
      day.(0, [3, 6, 9, 10, 11]) ++
        day.(1, [3, 15]) ++ day.(2, [3]) ++ day.(10, [3, 4]) ++ day.(12, [3]) ++ day.(60, [3])

    keep = Backup.keep(all, @now)

    names = fn d, hs ->
      for h <- hs,
          do:
            "core-#{Calendar.strftime(NaiveDateTime.new!(Date.add(~D[2026-03-20], -d), Time.new!(h, 0, 0)), "%Y%m%d%H%M")}.db.zst"
    end

    assert Enum.all?(names.(0, [10, 11]), &(&1 in keep))
    assert names.(0, [3]) |> hd() |> then(&(&1 not in keep))
    assert hd(names.(1, [15])) in keep and hd(names.(1, [3])) not in keep
    assert hd(names.(2, [3])) in keep
    # 10 and 12 days old fall in the same week bucket: the newest of them survives
    assert hd(names.(10, [4])) in keep and hd(names.(10, [3])) not in keep
    assert hd(names.(12, [3])) not in keep
    assert hd(names.(60, [3])) not in keep
  end

  test "a manual copy is kept 24 h and does not push out older days" do
    manual = for m <- 0..9, do: copy(NaiveDateTime.add(@now, -m * 60), true)
    sched = [copy(~N[2026-03-20 03:00:00]), copy(~N[2026-03-19 03:00:00]), copy(~N[2026-03-18 03:00:00])]
    keep = Backup.keep(manual ++ sched, @now)
    assert Enum.all?(sched, &(&1.file in keep))
    # at most 5 manual copies beyond the day picks
    assert Enum.count(manual, &(&1.file in keep)) <= 6
    old = copy(~N[2026-03-18 20:00:00], true)
    assert old.file in Backup.keep([old | sched], @now), "newest of its day stays even when manual"
    gone = copy(~N[2026-01-10 20:00:00], true)
    refute gone.file in Backup.keep([gone | sched], @now)
  end

  test "prune holds the kept copies under the byte cap, oldest first, never the newest 2", %{tmp_dir: dir} do
    # one copy a day for 12 days, 1000 bytes each (stands in for the ~250 MB real copies)
    names =
      for d <- 0..11 do
        name = "core-#{Calendar.strftime(NaiveDateTime.add(@now, -d * 86_400), "%Y%m%d%H%M")}.db.zst"
        File.write!(Path.join(dir, name), String.duplicate("x", 1000))
        name
      end

    res = Backup.prune(dir, @now, fn _ -> true end, 4_500)
    assert length(res.kept) == 4
    # the 4 newest days survive, the older ones went although the policy alone would keep them
    assert Enum.sort(Enum.take(names, 4)) == res.kept
    assert Enum.sort(Enum.drop(names, 4)) == res.removed
    assert Enum.all?(res.kept, &File.exists?(Path.join(dir, &1)))

    # a cap below the newest 2 never removes them
    res = Backup.prune(dir, @now, fn _ -> true end, 10)
    assert length(res.kept) == 2
  end

  property "keep policy over random stamps" do
    check all(
            offsets <- list_of({integer(0..(60 * 24 * 60)), boolean()}, max_length: 60),
            max_runs: 200
          ) do
      cs =
        offsets
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.map(fn {m, man} -> copy(NaiveDateTime.add(@now, -m * 60), man) end)

      keep = Backup.keep(cs, @now)
      sched = cs |> Enum.reject(& &1.manual) |> Enum.sort_by(& &1.stamp, {:desc, NaiveDateTime})
      assert MapSet.subset?(keep, MapSet.new(cs, & &1.file))
      # the newest 2 scheduled copies are always kept
      assert Enum.take(sched, 2) |> Enum.all?(&(&1.file in keep))
      # each of the last 7 days that has a copy keeps one
      for d <- 0..6 do
        date = Date.add(~D[2026-03-20], -d)

        if Enum.any?(cs, &(NaiveDateTime.to_date(&1.stamp) == date)),
          do: assert(Enum.any?(cs, &(&1.file in keep and NaiveDateTime.to_date(&1.stamp) == date)))
      end

      # bounded: 2 + 7 + 4 + 5 manual
      assert MapSet.size(keep) <= 18
      # idempotent
      assert Backup.keep(Enum.filter(cs, &(&1.file in keep)), @now) == keep
    end
  end

  test "backup_now writes a compressed manual copy that verifies; a corrupt one is detected and moved aside", %{
    tmp_dir: dir
  } do
    bdir = Path.join(dir, "bk")
    s = start(Path.join(dir, "db"), backup_dir: bdir)

    for i <- 1..5,
        do:
          {:ok, _} =
            EventStore.append(s, "t", Enum.map(1..100, &%{"type" => "a.x", "payload" => %{"i" => i, "j" => &1}}))

    assert {:ok, %{file: file, tag: "manual", events: 500}} = EventStore.backup_now(s)
    assert file =~ ~r/core-\d{12}-manual\.db\.zst$/
    assert {:ok, raw} = Backup.verify_copy(file)
    assert File.stat!(file).size < raw
    assert Backup.verify(file, 500) == :ok
    # edge_state.db (Persist) rides along beside the core copy
    assert Enum.sort(File.ls!(Path.dirname(file))) -- ["edge_state.db"] == [Path.basename(file)]

    # a copy truncated mid-file is detected by verify_copy
    bad = Path.join(Path.dirname(file), "core-202601010300.db.zst")
    File.write!(bad, binary_part(File.read!(file), 0, div(File.stat!(file).size, 2)))
    assert {:error, _} = Backup.verify_copy(bad)
    # one that does not even start as zstd is moved aside by prune and not counted
    junk = Path.join(Path.dirname(file), "core-202601020300.db.zst")
    File.write!(junk, String.duplicate("not zstd at all", 100))
    res = Backup.prune(Path.dirname(file), NaiveDateTime.utc_now())
    assert "core-202601020300.db.zst" in res.corrupt
    assert File.exists?(junk <> ".corrupt")
    assert Path.basename(file) in res.kept
  end
end
