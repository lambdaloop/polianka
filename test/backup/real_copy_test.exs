defmodule Polianka.RealCopyTest do
  @moduledoc """
  Step 22 proof on a COPY of the live `core.db` (never the live file), standing in for the soak:
  growth and replay parity with the storage flags off and on, a round trip of every event type of the
  replay fixture, the restore drill, compaction with vacuum, and the lean search schema.
  Excluded by default. Run with

      REALCOPY_DB=/path/copy.db REALCOPY_REPLAY=/path/replay.jsonl REALCOPY_WORK=/path/work \\
        mix test test/backup/real_copy_test.exs --only real_copy

  (or `--only part:growth` etc.). Every figure is printed as a `REALCOPY|name|json` line.
  """
  use ExUnit.Case, async: false
  alias Polianka.{Compaction, Drill, EventStore, Flags, Parity, Projection}
  alias Polianka.EventStore.{Reader, Segments}

  @moduletag :real_copy
  @moduletag timeout: :infinity

  defp copy_db, do: System.fetch_env!("REALCOPY_DB")
  defp work, do: System.get_env("REALCOPY_WORK") || "/tmp/real_copy_work"

  defp fresh(name) do
    dir = Path.join(work(), name)
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    dir
  end

  defp out(name, map), do: IO.puts("REALCOPY|#{name}|#{JSON.encode!(map)}")

  defp start(path, opts \\ []) do
    {:ok, s} =
      EventStore.start_link(
        [path: path, name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 30_000, read_pool: 2] ++
          opts
      )

    EventStore.await_ready(s, 600_000)
    s
  end

  defp flags(on?) do
    for f <- [:status_dedupe, :payload_zstd, :compaction],
        do: :persistent_term.put({Flags, f}, %{default: on?, topics: MapSet.new()})
  end

  defp stop(s), do: GenServer.stop(s, :normal, 120_000)

  defp fold_store(s) do
    Process.put(:fold, Projection.new())
    :ok = Reader.stream(s, :all, fn ev -> Process.put(:fold, Projection.apply(Process.get(:fold), ev)) end)
    Process.delete(:fold) |> Projection.dump()
  end

  # the 2 largest and the 2 first rows of every event type in the copy: the replay fixture holds
  # only input.* events, the copy holds all of them
  defp type_samples do
    path = Path.join(fresh("samples"), "src.db")
    File.cp!(copy_db(), path)
    src = start(path)
    :ets.new(:samples, [:named_table, :public, :bag])

    :ok =
      Reader.stream(src, :all, fn ev ->
        :ets.insert(
          :samples,
          {ev["type"], byte_size(JSON.encode!(ev["payload"])), ev["topic"], ev["ts"], ev["payload"]}
        )
      end)

    stop(src)

    res =
      :ets.tab2list(:samples)
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.flat_map(fn {_, rows} ->
        (Enum.take(rows, 2) ++ (rows |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(2))) |> Enum.uniq()
      end)
      |> Enum.map(fn {ty, _, t, ts, p} -> %{"type" => ty, "topic" => t, "ts" => ts, "payload" => p} end)

    :ets.delete(:samples)
    res
  end

  setup do
    on_exit(fn -> flags(true) end)
    File.mkdir_p!(work())
    :ok
  end

  # ---------------------------------------------------------------- growth + replay parity

  @tag part: :growth
  test "growth per 1000 events and replay parity, flags off vs on" do
    src_path = Path.join(fresh("growth_src"), "src.db")
    File.cp!(copy_db(), src_path)
    src = start(src_path)
    flags(true)
    off_dir = fresh("growth_off")
    on_dir = fresh("growth_on")
    off = start(Path.join(off_dir, "core.db"))
    on = start(Path.join(on_dir, "core.db"))

    # one pass: fold the source, append each event to both stores (same-topic runs of up to 200 per call)
    Process.put(:src, Projection.new())
    Process.put(:buf, {nil, []})
    Process.put(:n, 0)

    flush = fn ->
      case Process.get(:buf) do
        {_, []} ->
          :ok

        {t, evs} ->
          evs = Enum.reverse(evs)
          flags(false)
          {:ok, _} = EventStore.append(off, t, evs, 120_000)
          flags(true)
          {:ok, _} = EventStore.append(on, t, evs, 120_000)
          Process.put(:buf, {nil, []})
      end
    end

    :ok =
      Reader.stream(src, :all, fn ev ->
        Process.put(:src, Projection.apply(Process.get(:src), ev))
        Process.put(:n, Process.get(:n) + 1)
        e = Map.drop(ev, ["rowid", "seq"])
        {t, buf} = Process.get(:buf)
        if t != ev["topic"] or length(buf) >= 200, do: flush.()
        {_, buf} = Process.get(:buf)
        Process.put(:buf, {ev["topic"], [e | buf]})
      end)

    flush.()
    n = Process.get(:n)
    src_dump = Projection.dump(Process.get(:src))
    Process.delete(:src)

    flags(false)
    off_dump = fold_store(off)
    flags(true)
    on_dump = fold_store(on)

    {:ok, [[off_n]]} = EventStore.pool_read(off, "SELECT count(*) FROM events", [], 60_000)
    {:ok, [[on_n]]} = EventStore.pool_read(on, "SELECT count(*) FROM events", [], 60_000)
    {:ok, [[on_z]]} = EventStore.pool_read(on, "SELECT count(*) FROM events WHERE enc = 'z'", [], 60_000)
    stop(src)
    stop(off)
    stop(on)

    size = fn d -> File.stat!(Path.join(d, "core.db")).size end
    {so, sn} = {size.(off_dir), size.(on_dir)}

    # rowid-derived columns cannot match: the replay store hands out fresh rowids (the source has gaps)
    # and dedupe shifts them again, so those keys are scrubbed from every side
    scrub = fn dump ->
      Map.new(dump, fn {t, rows} -> {t, Enum.map(rows, &Map.reject(&1, fn {k, _} -> to_string(k) =~ "rowid" end))} end)
    end

    c = fn d -> d |> scrub.() |> Parity.canonical_json() end
    # build_gates stamps wall-clock time (it differs between two folds of the same stream, flags off included),
    # cost_samples and topic_ingest count status/ingest rows, so dropping duplicate statuses changes them by design
    {wall, by_design} = {["build_gates"], ["build_gates", "cost_samples", "topic_ingest"]}
    same_canon_off = c.(Map.drop(off_dump, wall)) == c.(Map.drop(src_dump, wall))
    same_canon_on = c.(Map.drop(on_dump, by_design)) == c.(Map.drop(src_dump, by_design))

    gates_diff =
      Enum.zip(scrub.(off_dump)["build_gates"], scrub.(src_dump)["build_gates"])
      |> Enum.find(fn {a, b} -> a != b end)
      |> then(fn
        nil -> nil
        {a, b} -> for {k, v} <- a, Map.get(b, k) != v, do: to_string(k)
      end)

    differing =
      for {t, rows} <- scrub.(on_dump),
          c.(%{t => rows}) != c.(%{t => Map.get(src_dump, t)}),
          do: "#{t}: on #{length(rows)} rows, source #{length(Map.get(src_dump, t))}"

    differing_off =
      for {t, rows} <- scrub.(off_dump),
          c.(%{t => rows}) != c.(%{t => Map.get(src_dump, t)}),
          do: "#{t}: off #{length(rows)} rows, source #{length(Map.get(src_dump, t))}"

    out("growth", %{
      input_events: n,
      off: %{events: off_n, bytes: so, bytes_per_1000: div(so * 1000, n)},
      on: %{events: on_n, compressed_rows: on_z, bytes: sn, bytes_per_1000: div(sn * 1000, n)},
      events_skipped_by_dedupe: off_n - on_n,
      growth_reduction_pct: Float.round((1 - sn / so) * 100, 1),
      projection_off_equals_source_scrubbed: same_canon_off,
      projection_on_equals_source_scrubbed: same_canon_on,
      tables_differing_on: differing,
      tables_differing_off: differing_off,
      build_gates_differing_keys: gates_diff
    })

    assert same_canon_off
    assert same_canon_on
    assert sn <= so * 0.6, "growth only #{Float.round((1 - sn / so) * 100, 1)}% lower"
  end

  # ---------------------------------------------------------------- round trip of every event type

  @tag part: :roundtrip
  test "every event type of the replay fixture survives zstd and the store, plain and padded" do
    fixture = System.fetch_env!("REALCOPY_REPLAY") |> File.stream!() |> Enum.map(&JSON.decode!/1)
    lines = fixture ++ type_samples()
    types = lines |> Enum.map(& &1["type"]) |> Enum.uniq() |> Enum.sort()

    for {variant, pad?} <- [plain: false, padded: true], on? <- [false, true] do
      flags(on?)
      dir = fresh("rt_#{variant}_#{on?}")
      s = start(Path.join(dir, "core.db"))

      evs =
        lines
        |> Enum.with_index()
        |> Enum.map(fn {l, i} ->
          p =
            if pad?, do: Map.put(l["payload"], "_pad", String.duplicate("round trip padding ", 80)), else: l["payload"]

          # a node of its own per event: the dedupe flag must not drop any of them here
          {l["topic"], %{"type" => l["type"], "ts" => l["ts"], "node" => "rt#{i}", "payload" => p}}
        end)

      for {t, e} <- evs, do: {:ok, _} = EventStore.append(s, t, [e], 60_000)
      back = :ets.new(:back, [:ordered_set])
      :ok = Reader.stream(s, :all, fn ev -> :ets.insert(back, {ev["rowid"], ev["type"], ev["payload"]}) end)
      rows = :ets.tab2list(back)
      :ets.delete(back)
      assert length(rows) == length(evs)

      bad =
        Enum.zip(evs, rows)
        |> Enum.reject(fn {{_t, e}, {_, ty, p}} -> e["type"] == ty and e["payload"] == p end)

      {:ok, z} = EventStore.pool_read(s, "SELECT type, count(*) FROM events WHERE enc = 'z' GROUP BY type", [], 60_000)
      stop(s)

      out("roundtrip", %{
        variant: variant,
        flags_on: on?,
        events: length(evs),
        types: length(types),
        mismatches: length(bad),
        compressed_rows: z |> Enum.map(&Enum.at(&1, 1)) |> Enum.sum(),
        compressed_types: z |> Enum.map(&hd/1) |> Enum.sort()
      })

      assert bad == []
    end

    out("roundtrip_types", %{
      fixture_types: fixture |> Enum.map(& &1["type"]) |> Enum.uniq() |> Enum.sort(),
      all_types: types
    })
  end

  # ---------------------------------------------------------------- restore drill

  @tag part: :drill
  test "drill restores base + day segments + newest copy equal to the live copy" do
    alias Polianka.EventStore.Sql
    live_path = Path.join(fresh("drill_live"), "core.db")
    File.cp!(copy_db(), live_path)
    live = start(live_path)
    {:ok, [[total, max_rowid]]} = EventStore.pool_read(live, "SELECT count(*), max(rowid) FROM events", [], 60_000)
    cut = div(max_rowid * 6, 10)
    base_upto = div(max_rowid * 3, 10)

    # the backup copy: the same db as it was when 60% of the events existed
    part_path = Path.join(fresh("drill_part"), "core.db")
    File.cp!(copy_db(), part_path)
    part = start(part_path)
    {:ok, _} = EventStore.call(part, {:q, "DELETE FROM events WHERE rowid > #{cut}", []}, 600_000)
    {:ok, %{file: copy_file} = bk} = EventStore.backup_now(part, 600_000)
    stop(part)

    # segments: base up to 30%, minute files after it (older days, plus one of today), closed days merged
    seg = Path.join(fresh("drill_seg"), "segments")
    reader = fn sql, params -> EventStore.pool_read(live, sql, params, 120_000) end
    t0 = System.monotonic_time(:millisecond)
    {:ok, base} = Segments.export_base(reader, seg, upto: base_upto, rows: 20_000)
    cols = Enum.join(Sql.event_cols(), ", ")
    chunk = 20_000

    chunks =
      Stream.iterate(base_upto, &(&1 + chunk))
      |> Enum.take_while(&(&1 < max_rowid))
      |> Enum.with_index()

    for {from, i} <- chunks do
      {:ok, rows} =
        reader.("SELECT #{cols} FROM events WHERE rowid > ?1 AND rowid <= ?2 ORDER BY rowid", [
          from,
          min(from + chunk, max_rowid)
        ])

      last? = i == length(chunks) - 1

      stamp =
        if last?,
          do: Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M"),
          else: "202601#{String.pad_leading("#{1 + div(i, 2)}", 2, "0")}#{String.pad_leading("#{rem(i, 2)}", 2, "0")}00"

      {:ok, _, _} = Segments.write(seg, rows, fn f, l -> "#{stamp}-#{f}-#{l}.jsonl.zst" end)
    end

    minute_files = length(Segments.infos(seg))
    {:ok, days} = Segments.compact_days(seg, apply: true)
    seg_ms = System.monotonic_time(:millisecond) - t0
    infos = Segments.infos(seg)
    cov = Segments.verify_coverage(reader, seg)

    # the drill with no mirror, and with a mirror that holds every blob the events reference
    {:ok, shas} = EventStore.pool_read(live, "SELECT sha256 FROM blobs", [], 60_000)
    mirror = Path.join(fresh("drill_mirror"), "m")

    run = fn m ->
      t = System.monotonic_time(:millisecond)

      res =
        Drill.run(%{
          backups_dir: Path.dirname(copy_file),
          segments_dir: seg,
          mirror_dir: m,
          scratch: Path.join(fresh("drill_scratch"), "s"),
          live: fn sql, p -> EventStore.pool_read(live, sql, p, 120_000) end
        })

      {res, System.monotonic_time(:millisecond) - t}
    end

    {res_nomirror, _} = run.(Path.join(work(), "drill_no_mirror"))

    for [sha] <- shas do
      p = Path.join([mirror, String.slice(sha, 0, 2), String.slice(sha, 2..-1//1)])
      File.mkdir_p!(Path.dirname(p))
      File.write!(p, "x")
    end

    {res, drill_ms} = run.(mirror)

    # segments alone into an empty store: equal to the live copy
    empty = start(Path.join(fresh("drill_empty"), "core.db"))
    {:ok, rs} = Segments.restore(seg, empty)

    sums = fn s ->
      EventStore.pool_read(s, "SELECT count(*), sum(rowid), sum(seq), max(rowid) FROM events", [], 120_000)
    end

    {:ok, live_sums} = sums.(live)
    {:ok, empty_sums} = sums.(empty)
    summary_equal = Segments.summary(live) == Segments.summary(empty)
    stop(empty)

    out("drill", %{
      live_events: total,
      live_max_rowid: max_rowid,
      copy_events_at_cut: res.events,
      copy_max_rowid: cut,
      copy_file_bytes: File.stat!(copy_file).size,
      backup_info: Map.take(bk, [:file]),
      segment_files_before_day_merge: minute_files,
      base_files: base.files,
      base_rows: base.rows,
      day_merge: days,
      segment_files_after: Enum.map(infos, &Map.take(&1, [:kind, :date, :first, :last])),
      segment_prep_ms: seg_ms,
      coverage: Map.take(cov, [:ok, :files, :rows, :uncovered]),
      drill:
        Map.take(res, [
          :ok,
          :events,
          :max_rowid,
          :replayed,
          :restored_rowid,
          :parity,
          :blobs_checked,
          :blobs_missing,
          :problems
        ]),
      drill_ms: drill_ms,
      drill_without_mirror: Map.take(res_nomirror, [:ok, :blobs_checked, :blobs_missing]),
      segments_only_restore: %{events: rs.events, live: live_sums, restored: empty_sums, summary_equal: summary_equal}
    })

    assert res.ok, inspect(res.problems)
    assert res.restored_rowid == max_rowid
    assert live_sums == empty_sums and summary_equal
    assert cov.ok
    refute res_nomirror.ok
    stop(live)
  end

  # ---------------------------------------------------------------- compaction + reencode + vacuum

  @tag part: :compaction
  test "compaction and reencode on the copy keep the replay equal and give the pages back" do
    path = Path.join(fresh("comp"), "core.db")
    File.cp!(System.get_env("REALCOPY_VAC") || copy_db(), path)
    flags(true)
    s = start(path)
    seg = Path.join(fresh("comp_seg"), "segments")
    reader = fn sql, params -> EventStore.pool_read(s, sql, params, 120_000) end
    {:ok, [[max_rowid]]} = EventStore.pool_read(s, "SELECT max(rowid) FROM events", [], 60_000)
    {:ok, exp} = Segments.export_base(reader, seg, upto: max_rowid, rows: 20_000)

    # the copy has no checkpoints: put one per topic at the newest seq, as the topic servers do
    {:ok, tops} = EventStore.pool_read(s, "SELECT topic, max(seq) FROM events GROUP BY topic", [], 60_000)
    for [t, q] <- tops, do: :ok = EventStore.checkpoint_put(s, t, q, %{"real_copy" => true})

    before_fold = fold_store(s)
    {:ok, [[n0]]} = EventStore.pool_read(s, "SELECT count(*) FROM events", [], 60_000)
    {:ok, [[av]]} = EventStore.pool_read(s, "PRAGMA auto_vacuum", [], 60_000)
    {:ok, [[pc0]]} = EventStore.pool_read(s, "PRAGMA page_count", [], 60_000)

    dry = Compaction.run(s, seg, false)
    t0 = System.monotonic_time(:millisecond)
    applied = Compaction.run(s, seg, true)
    ms = System.monotonic_time(:millisecond) - t0
    again = Compaction.run(s, seg, true)

    {:ok, [[n1]]} = EventStore.pool_read(s, "SELECT count(*) FROM events", [], 60_000)
    {:ok, [[free]]} = EventStore.pool_read(s, "PRAGMA freelist_count", [], 60_000)
    {:ok, [[pc1]]} = EventStore.pool_read(s, "PRAGMA page_count", [], 60_000)
    {:ok, [[zc]]} = EventStore.pool_read(s, "SELECT count(*) FROM events WHERE enc = 'z'", [], 60_000)
    {:ok, by_type} = EventStore.pool_read(s, "SELECT type, count(*) FROM events GROUP BY type", [], 60_000)
    after_fold = fold_store(s)
    stop(s)
    ps = 4096
    c = &Parity.canonical_json/1

    out("compaction", %{
      segments_exported: exp,
      checkpoints: length(tops),
      auto_vacuum_before: av,
      events_before: n0,
      events_after: n1,
      dry_run: dry,
      applied: applied,
      apply_ms: ms,
      second_pass: again,
      pages_before: pc0,
      pages_after: pc1,
      freelist_after: free,
      bytes_before: pc0 * ps,
      bytes_after: File.stat!(path).size,
      compressed_rows_after: zc,
      superseded_types_left: for([t, k] <- by_type, t == "node.snapshot", do: k),
      fold_equal_raw: before_fold == after_fold,
      fold_equal_canonical: c.(before_fold) == c.(after_fold)
    })

    assert c.(before_fold) == c.(after_fold)
    assert applied.deleted == dry.candidates
    assert again.deleted == 0
    assert free == 0
  end

  # ---------------------------------------------------------------- lean search schema vs schema 1

  @tag part: :search
  test "lean search.db (schema 2) against the old schema on the copy: size, backfill and query latency" do
    alias Polianka.EventStore.Sql

    src = File.read!("lib/polianka/search/search.ex")

    old_src =
      src
      |> String.replace("defmodule Polianka.Search do", "defmodule Polianka.SearchV1Bench do")
      |> String.replace("@schema_version 2", "@schema_version 1")
      |> String.replace("prefix = '3');", "prefix = '2 3 4');")
      |> String.replace("tri USING fts5(title, doc_id,", "tri USING fts5(title, body,")
      |> String.replace(
        "INSERT INTO tri(rowid, title, doc_id) VALUES (new.rowid, new.title, new.doc_id)",
        "INSERT INTO tri(rowid, title, body) VALUES (new.rowid, new.title, new.body)"
      )
      |> String.replace(
        "INSERT INTO tri(tri, rowid, title, doc_id) VALUES ('delete', old.rowid, old.title, old.doc_id)",
        "INSERT INTO tri(tri, rowid, title, body) VALUES ('delete', old.rowid, old.title, old.body)"
      )
      |> String.replace("AFTER UPDATE OF title, body, doc_id ON docs", "AFTER UPDATE OF title, body ON docs")

    unless Code.ensure_loaded?(Polianka.SearchV1Bench), do: Code.compile_string(old_src)
    assert old_src != src

    unless Process.whereis(Polianka.PubSub),
      do:
        (fn ->
           {:ok, pid} = Phoenix.PubSub.Supervisor.start_link(name: Polianka.PubSub)
           Process.unlink(pid)
         end).()

    db = Path.join(fresh("search_core"), "core.db")
    File.cp!(copy_db(), db)
    store = start(db)

    build = fn mod, name ->
      path = Path.join(fresh("search_#{name}"), "search.db")
      t0 = System.monotonic_time(:millisecond)
      opts = [name: nil, path: path, store: store, subscribe: false, backfill: true, transcript_ms: nil]
      {:ok, pid} = mod.start_link(opts)
      true = mod.await_backfill(pid, 1_800_000)
      ms = System.monotonic_time(:millisecond) - t0
      {:ok, st} = mod.status(pid)
      {pid, path, ms, st}
    end

    {lean, lean_path, lean_ms, lean_st} = build.(Polianka.Search, "lean")
    {old, old_path, old_ms, old_st} = build.(Polianka.SearchV1Bench, "old")
    GenServer.stop(lean)
    GenServer.stop(old)

    # the servers hold their db exclusively: sample queries from the finished lean file, then reopen both
    {:ok, rdb} = Exqlite.Sqlite3.open(lean_path, mode: :readonly)
    {:ok, docs} = Sql.all(rdb, "SELECT doc_id, title, body FROM docs WHERE title != '' ORDER BY rowid")
    ndocs = length(docs)
    pick = fn n -> docs |> Enum.take_every(max(div(ndocs, n), 1)) |> Enum.take(n) end

    words = fn text ->
      text |> String.split(~r/[^[:alnum:]_]+/u, trim: true) |> Enum.filter(&(String.length(&1) >= 5))
    end

    word_qs = pick.(60) |> Enum.flat_map(fn [_, t, _] -> Enum.take(words.(t), 1) end)
    body_qs = pick.(60) |> Enum.flat_map(fn [_, _, b] -> Enum.take(words.(String.slice(b, 0, 400)), 1) end)
    id_qs = pick.(40) |> Enum.map(fn [id, _, _] -> id |> String.split(":") |> List.last() |> String.slice(0, 8) end)
    prefix_qs = word_qs |> Enum.map(&(String.slice(&1, 0, 3) <> "*"))
    sub_qs = word_qs |> Enum.map(&String.slice(&1, 1, 4)) |> Enum.filter(&(String.length(&1) == 4))
    phrase_qs = pick.(30) |> Enum.map(fn [_, t, _] -> t |> String.split() |> Enum.take(2) |> Enum.join(" ") end)
    Exqlite.Sqlite3.close(rdb)

    reopen = fn mod, path ->
      opts = [name: nil, path: path, store: store, subscribe: false, backfill: true, transcript_ms: nil]
      {:ok, pid} = mod.start_link(opts)
      true = mod.await_backfill(pid, 1_800_000)
      pid
    end

    lean = reopen.(Polianka.Search, lean_path)
    old = reopen.(Polianka.SearchV1Bench, old_path)

    groups = [word: word_qs, body_word: body_qs, doc_id: id_qs, prefix: prefix_qs, substring: sub_qs, phrase: phrase_qs]

    time = fn mod, pid, qs ->
      for q <- qs do
        t = System.monotonic_time(:microsecond)
        r = mod.search(q, server: pid, limit: 20, timeout: 60_000)
        us = System.monotonic_time(:microsecond) - t

        n =
          case r do
            {:ok, %{total: n}} -> n
            _ -> -1
          end

        {us, n}
      end
    end

    pct = fn xs, p -> xs |> Enum.sort() |> Enum.at(min(trunc(length(xs) * p), length(xs) - 1)) end

    # warm both, then measure
    for {_, qs} <- groups,
        do:
          (
            time.(Polianka.Search, lean, qs)
            time.(Polianka.SearchV1Bench, old, qs)
          )

    lat =
      for {g, qs} <- groups do
        l = time.(Polianka.Search, lean, qs)
        o = time.(Polianka.SearchV1Bench, old, qs)
        lu = Enum.map(l, &elem(&1, 0))
        ou = Enum.map(o, &elem(&1, 0))

        %{
          group: g,
          queries: length(qs),
          lean_p50_ms: pct.(lu, 0.5) / 1000,
          lean_p95_ms: pct.(lu, 0.95) / 1000,
          old_p50_ms: pct.(ou, 0.5) / 1000,
          old_p95_ms: pct.(ou, 0.95) / 1000,
          lean_hits_zero: Enum.count(l, &(elem(&1, 1) == 0)),
          old_hits_zero: Enum.count(o, &(elem(&1, 1) == 0)),
          same_total: Enum.zip(l, o) |> Enum.count(fn {a, b} -> elem(a, 1) == elem(b, 1) end)
        }
      end

    GenServer.stop(lean)
    GenServer.stop(old)
    stop(store)
    sz = fn path -> File.stat!(path).size end

    out("search", %{
      docs: ndocs,
      lean: %{bytes: sz.(lean_path), backfill_ms: lean_ms, status: Map.take(lean_st, [:docs, :backfill])},
      old: %{bytes: sz.(old_path), backfill_ms: old_ms, status: Map.take(old_st, [:docs, :backfill])},
      latency: lat
    })

    assert sz.(lean_path) < sz.(old_path)
  end

  # ---------------------------------------------------------------- segment format: JSON text vs payload as stored

  @tag part: :segments
  test "segment size: payload as JSON text against per-row zstd as stored (base64), both inside a file zstd" do
    alias Polianka.EventStore.Sql
    db = Path.join(fresh("segfmt"), "core.db")
    File.cp!(copy_db(), db)
    store = start(db)
    cols = Sql.event_cols()
    {:ok, [[max_rowid]]} = EventStore.pool_read(store, "SELECT max(rowid) FROM events", [], 60_000)
    pi = Enum.find_index(cols, &(&1 == "payload"))

    totals =
      Stream.iterate(0, &(&1 + 20_000))
      |> Enum.take_while(&(&1 < max_rowid))
      |> Enum.reduce(%{rows: 0, raw_json: 0, text_zst: 0, stored_zst: 0, stored_raw: 0}, fn from, acc ->
        {:ok, rows} =
          EventStore.pool_read(
            store,
            "SELECT #{Enum.join(cols, ", ")} FROM events WHERE rowid > ?1 AND rowid <= ?2 ORDER BY rowid",
            [from, from + 20_000],
            120_000
          )

        text =
          Enum.map(rows, fn r ->
            r = List.update_at(r, pi, &Reader.payload/1)
            [JSON.encode!(Map.new(Enum.zip(cols, r))), ?\n]
          end)

        stored =
          Enum.map(rows, fn r ->
            p = Reader.payload(Enum.at(r, pi))
            z = if byte_size(p) > 1024, do: Base.encode64(EventStore.zstd(p)), else: p
            r = List.replace_at(r, pi, z)
            [JSON.encode!(Map.new(Enum.zip(cols, r))), ?\n]
          end)

        %{
          rows: acc.rows + length(rows),
          raw_json: acc.raw_json + IO.iodata_length(text),
          text_zst: acc.text_zst + byte_size(EventStore.zstd(text)),
          stored_zst: acc.stored_zst + byte_size(EventStore.zstd(stored)),
          stored_raw: acc.stored_raw + IO.iodata_length(stored)
        }
      end)

    stop(store)
    out("segments_format", totals)
    assert totals.text_zst < totals.stored_zst
  end
end
