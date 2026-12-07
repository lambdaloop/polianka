defmodule Polianka.Records.MonitorsTest do
  use ExUnit.Case, async: false

  alias Polianka.Records.{Monitors, Record, Store}
  alias Polianka.Records.Monitors.{Log, Slow}
  import Polianka.Test.MonitorsFx

  @recs_qnt Path.expand("../../dev/sessions/records-build/quint/recs.qnt", __DIR__)

  # the safety section of dev/sessions/records-build/quint/recs.qnt (also checked against the file when present)
  @safety ~w(CopyFromHome NoDupRows AtMostOnceToModel NeverRefused DraftOnlyOnAccept StatusTruthful DisplayNoHole
             SingleDaemon NoKillMidTool StartOnlyLeased NoWrongModelTurn NoBootRefusal NoUnauthorizedRun NoLiliForDeclared
             OneInstallEach OneMergeEach OneLive GrantWithinWanted GrantNoLapse CrashLoopBounded CopyIsPrefix
             NotSentMeansNotSent NoWriteOutsideGrant GrantAppliedByNextCall ChildStopsFirst StaleCardNeverBlocks OneHome
             OneRunEach TuiNoHole NoFalseDone OnceEach)

  setup do
    Log.clear()
    Monitors.unwatch_all()

    on_exit(fn ->
      Log.clear()
      Monitors.unwatch_all()
    end)

    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    %{store: {:conn, db}}
  end

  # {prop, records that break it, nearby records that do not}
  @cases [
    {"SeenNotAboveWanted", [w("watch", "a"), s("watch", "a", seen_version: 2)], [w("watch", "a"), s("watch", "a")]},
    {"DeadlineHasReason", [q("wake", "k", state: "running", deadline_ms: -1_000_000)],
     [q("wake", "k", state: "running", reason: "x", deadline_ms: -1_000_000)]},
    {"EffectKeyOnce", [q("land", "a", data: %{"effect_key" => "e"}), q("land", "b", data: %{"effect_key" => "e"})],
     [
       q("land", "a", data: %{"effect_key" => "e"}),
       q("land", "b", state: "cancelled", reason: "x", data: %{"effect_key" => "e"})
     ]},
    {"ValidShape", [%Record{kind: "watch", id: "a", half: "bogus"}], [w("watch", "a")]},
    {"CopyFromHome", [s("copy_check", "t1", data: %{"extra" => 2})], [s("copy_check", "t1", data: %{"extra" => 0})]},
    {"CopyIsPrefix", [s("copy_check", "t1", data: %{"prefix" => false})],
     [s("copy_check", "t1", state: "degraded", data: %{"prefix" => false})]},
    {"NoDupRows", [s("copy_check", "t1", data: %{"dups" => 1})], [s("copy_check", "t1", data: %{"dups" => 0})]},
    {"AtMostOnceToModel", [q("message", "m", data: %{"model_got" => 2})],
     [q("message", "m", data: %{"model_got" => 1})]},
    {"StatusTruthful", [q("message", "m", state: "done", data: %{"model_got" => 0})],
     [q("message", "m", state: "done", data: %{"model_got" => 1})]},
    {"NotSentMeansNotSent", [q("message", "m", state: "failed", data: %{"model_got" => 1})],
     [q("message", "m", state: "failed", data: %{"model_got" => 0})]},
    {"SingleDaemon", [s("session_run", "x", data: %{"daemons" => 2})],
     [s("session_run", "x", data: %{"daemons" => 1})]},
    {"CrashLoopBounded", [s("sandbox", "x", data: %{"fail_starts" => 3})],
     [s("sandbox", "x", data: %{"fail_starts" => 2})]},
    {"OneInstallEach", [s("release", "x", data: %{"installs" => %{"1.2" => 2}})],
     [s("release", "x", data: %{"installs" => %{"1.2" => 1}})]},
    {"NoBootRefusal", [q("wake", "k", state: "failed", reason: "connection refused")],
     [q("wake", "k", state: "failed", reason: "timeout")]},
    {"NoUnauthorizedRun", [q("wake", "k", writer: "lili")], [q("wake", "k")]},
    {"OneMergeEach", [q("land", "a", data: %{"effect_key" => "e"}), q("land", "b", data: %{"effect_key" => "e"})],
     [q("land", "a", data: %{"effect_key" => "e"}), q("land", "b", data: %{"effect_key" => "f"})]},
    {"OneRunEach", [q("prune", "a", data: %{"effect_key" => "e"}), q("prune", "b", data: %{"effect_key" => "e"})],
     [q("prune", "a", data: %{"effect_key" => "e"})]},
    {"OnceEach", [q("wake", "a", data: %{"effect_key" => "e"}), q("wake", "b", data: %{"effect_key" => "e"})],
     [q("wake", "a", data: %{"effect_key" => "e"}), q("message", "b", data: %{"effect_key" => "e"})]},
    {"OneLive",
     [
       q("land", "a", state: "running", data: %{"repo" => "r"}),
       q("land", "b", state: "running", data: %{"repo" => "r"})
     ],
     [
       q("land", "a", state: "running", data: %{"repo" => "r"}),
       q("land", "b", state: "running", data: %{"repo" => "s"})
     ]},
    {"GrantWithinWanted", [w("grant", "g", data: %{"state" => "ro"}), s("grant", "g", data: %{"state" => "rw"})],
     [w("grant", "g", data: %{"state" => "ro"}), s("grant", "g", data: %{"state" => "ro"})]},
    {"OneHome", [s("topic_home", "t1", data: %{"running_on" => ["m1", "m2"]})],
     [s("topic_home", "t1", data: %{"running_on" => ["m1"]})]},
    {"NoSilentRun", [q("action", "a", state: "running", data: %{"name" => "x", "started_ms" => -1_000_000})],
     [
       q("action", "a", state: "running", reason: "no output since x", data: %{"started_ms" => -1_000_000}),
       q("action", "b", state: "running", data: %{"last_output_ms" => 0})
     ]},
    {"NoFalseDone", [s("watch", "w", state: "done", data: %{"outcome" => "failed"})],
     [s("watch", "w", state: "done", data: %{"outcome" => "ok"})]}
  ]

  for {prop, bad, good} <- @cases do
    @prop prop
    @bad bad
    @good good
    test "#{prop}: nonzero on a breaking record set, zero on a nearby clean one" do
      assert [%{prop: @prop} | _] = Monitors.check(@prop, @bad, %{store: "s", now: 1_000})
      assert Monitors.check(@prop, @good, %{store: "s", now: 1_000}) == []
    end
  end

  test "every safety property of recs.qnt has a row, plus the generic checks" do
    names = for %{prop: p} <- Monitors.checks(), do: p
    assert length(names) == length(Enum.uniq(names))

    if File.exists?(@recs_qnt) do
      body = File.read!(@recs_qnt)
      [_, safety] = String.split(body, ~r/\/\/[^\n]*[Ss]afety[^\n]*\n/, parts: 2)
      spec = Regex.scan(~r/^\s*val\s+([A-Z]\w*)\s*=/m, safety) |> Enum.map(fn [_, n] -> n end)
      spec = Enum.take_while(spec, &(&1 != "Liveness"))
      assert spec != []
      assert spec -- names == []
    end

    assert length(@safety) == 31
    assert @safety -- names == []

    for g <- ~w(SeenNotAboveWanted FinalNeverChanges DeadlineHasReason EffectKeyOnce ValidShape), do: assert(g in names)
    assert length(names) >= 36
  end

  test "FinalNeverChanges: a final request that changes after a pass is nonzero" do
    done = q("wake", "k", state: "done", reason: "woke")
    memo = Monitors.final_memo([done], "s", %{})
    assert Monitors.check("FinalNeverChanges", [done], %{store: "s", memo: memo}) == []
    reopened = %{done | state: "running"}

    assert [%{detail: "final done became running"}] =
             Monitors.check("FinalNeverChanges", [reopened], %{store: "s", memo: memo})

    changed = %{done | reason: "other"}

    assert [%{detail: "final request changed"}] =
             Monitors.check("FinalNeverChanges", [changed], %{store: "s", memo: memo})
  end

  test "OneHome across stores: two machines each running the topic" do
    a = s("topic_home", "t1", state: "running", writer: "machine:a")
    b = s("topic_home", "t1", state: "running", writer: "machine:b")
    assert [%{prop: "OneHome"}, %{prop: "OneHome"}] = Monitors.check_across([{"s1", [a]}, {"s2", [b]}])
    assert Monitors.check_across([{"s1", [a]}, {"s2", [a]}]) == []
  end

  test "a store written through the real API is clean, and run/1 reports zero or no data", %{store: st} do
    {:ok, _} = Store.want(st, "lili", "watch", "w1", %{topic: "t1", owner: "node:t1"})
    {:ok, _} = Store.see(st, "node:t1", "watch", "w1", %{seen_version: 1, reason: "applied"})
    {:ok, _} = Store.request(st, "hub", "wake", "k1", %{topic: "t1", owner: "session:a", parent: "watch:w1"})
    assert :ok = Monitors.assert_zero(st)

    r = Monitors.run(stores: [st], now: 10_000)
    assert Monitors.nonzero(r) == []
    rows = Map.new(r.rows, &{&1.prop, &1})
    assert rows["SeenNotAboveWanted"].status == :zero
    assert rows["CopyFromHome"].status == :no_data
    assert rows["NoLiliForDeclared"].status == :no_data
    assert [%{status: :ok, records: 3}] = r.stores
  end

  test "a broken store makes its monitor nonzero with samples", %{store: {:conn, db} = st} do
    bad = q("message", "m1", data: %{"model_got" => 2}, owner: "session:a", seq: 1, updated_ms: 1)
    raw!(db, bad)
    assert_raise RuntimeError, ~r/AtMostOnceToModel message:m1/, fn -> Monitors.assert_zero(st) end
    r = Monitors.run(stores: [st], now: 10_000)
    assert "AtMostOnceToModel" in Monitors.nonzero(r)
    row = Enum.find(r.rows, &(&1.prop == "AtMostOnceToModel"))
    assert row.count == 1
    assert [%{id: "m1"}] = row.samples
  end

  test "every store unreadable makes the record rows unreadable" do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    r = Monitors.run(stores: [{:conn, db}], now: 1)
    assert [%{status: :unreadable}] = r.stores
    assert Enum.find(r.rows, &(&1.prop == "SeenNotAboveWanted")).status == :unreadable
  end

  test "breaches go to telemetry and the log and count in the next pass" do
    tmp = Path.join(System.tmp_dir!(), "mon-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    file = Path.join(tmp, "monitors.log")
    :ok = Log.open(file, 86_400_000)
    ref = :telemetry_test.attach_event_handlers(self(), [[:polianka, :records, :breach]])
    Monitors.breach("NoKillMidTool", "t1", %{session: "a"})
    assert_receive {[:polianka, :records, :breach], ^ref, %{count: 1}, %{prop: "NoKillMidTool"}}
    r = Monitors.run(stores: [])
    row = Enum.find(r.rows, &(&1.prop == "NoKillMidTool"))
    assert row.status == :nonzero and row.breaches == 1
    assert File.read!(file) =~ "NoKillMidTool"
    # a restart reloads the file
    Log.clear()
    :ok = Log.open(file, 86_400_000)
    assert Log.counts(86_400_000, System.system_time(:millisecond))["NoKillMidTool"] == 1
  end

  test "allow? refuses a flip to shadow or new while a monitor of the kind is nonzero" do
    nonzero = %{
      rows: [
        %{prop: "OnceEach", lane: "D2", status: :nonzero, kinds: ["wake"], samples: [%{kind: "wake", topic: "t1"}]}
      ]
    }

    zero = %{rows: [%{prop: "OnceEach", lane: "D2", status: :zero, kinds: ["wake"], samples: []}]}
    assert {:error, {:monitors, ["OnceEach"]}} = Monitors.allow?("wake", "t1", "new", nonzero)
    assert :ok = Monitors.allow?("wake", "t1", "old", nonzero)
    assert :ok = Monitors.allow?("wake", "t1", "new", zero)
    assert Monitors.blocking?("wake", nil, nonzero)
  end

  test "machine monitors report through monitor records and count on the hub", %{store: st} do
    {:ok, _} = Monitors.want_report(st, "machine:m1")
    {:ok, _} = Monitors.report(st, "machine:m1", %{rows: [%{prop: "NoKillMidTool", status: :nonzero, count: 2}]})
    r = Monitors.run(stores: [st], now: 1)
    assert [%{owner: "machine:m1", counts: %{"NoKillMidTool" => 2}}] = r.machines
    assert "NoKillMidTool" in Monitors.nonzero(r)
    assert {:error, :no_wanted} = Monitors.report(st, "machine:zz", %{rows: []})
  end

  test "slow reads: count, max and cap hits of the last day" do
    dir = Path.join(System.tmp_dir!(), "slow-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    now = System.system_time(:millisecond)
    at = fn ms -> ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601() end
    line = fn t, k, ms -> JSON.encode!(%{at: at.(t), kind: k, ms: ms}) end

    File.write!(
      Path.join(dir, "slow.log"),
      Enum.join([line.(now, "page", 2500), line.(now, "page", 300), "junk"], "\n")
    )

    File.write!(Path.join(dir, "slow.log.1"), line.(now - 2 * 86_400_000, "page", 9000))
    assert %{"page" => %{n: 2, max_ms: 2500, cap_hits: 1}} = Slow.summary(dir, 86_400_000, now)
    assert Slow.summary(nil) == %{}
  end

  test "records whose data is not a map do not crash the checks" do
    odd = [
      s("copy_check", "t1", data: [1, 2]),
      q("message", "m", data: 5),
      s("release", "r", data: "x"),
      w("watch", "a", data: [1]),
      s("watch", "a", data: 3)
    ]

    vs = Monitors.violations(odd, %{store: "s"})
    refute Enum.any?(vs, &String.starts_with?(&1.detail, "check crashed"))
    assert %{rows: rows} = Monitors.run(stores: [], now: 1)
    assert length(rows) == length(Monitors.checks())
  end

  test "a check that crashes counts as one violation of that check, the others still run" do
    vs = Monitors.violations([:junk, w("watch", "a"), s("watch", "a", seen_version: 2)], %{store: "s"})
    assert Enum.any?(vs, &(&1.prop == "SeenNotAboveWanted"))
    assert Enum.all?(vs, &is_binary(&1.detail))
  end

  test "DeadlineHasReason: the sweep grace and a reason on the request or on seen" do
    now = 1_000_000
    ctx = %{store: "s", now: now, grace_ms: 1_000}
    check = &Monitors.check("DeadlineHasReason", &1, ctx)
    # within the grace: the runner sweep has not had its chance yet
    assert check.([q("wake", "k", state: "running", deadline_ms: now - 500)]) == []
    assert [_] = check.([q("wake", "k", state: "running", deadline_ms: now - 5_000)])
    assert check.([q("wake", "k", state: "running", reason: "waiting on node", deadline_ms: now - 5_000)]) == []
    late = w("watch", "a", version: 2, deadline_ms: now - 5_000)
    assert [_] = check.([late])
    assert [_] = check.([late, s("watch", "a", seen_version: 1, reason: nil)])
    assert check.([late, s("watch", "a", seen_version: 1, reason: "node offline")]) == []
    assert check.([late, s("watch", "a", seen_version: 2)]) == []
  end

  test "breach rows are no data until some node watches the property" do
    r = Monitors.run(stores: [], now: 1)
    assert Enum.find(r.rows, &(&1.prop == "NoKillMidTool")).status == :no_data
    Monitors.watch(["NoKillMidTool"])
    r = Monitors.run(stores: [], now: 1)
    assert Enum.find(r.rows, &(&1.prop == "NoKillMidTool")).status == :zero
  end

  test "a machine report carries what that machine watches", %{store: st} do
    {:ok, _} = Monitors.want_report(st, "machine:m1")
    {:ok, _} = Monitors.report(st, "machine:m1", %{rows: []})
    Monitors.watch(["NoKillMidTool"])
    {:ok, _} = Monitors.report(st, "machine:m1", %{rows: []})
    Monitors.unwatch_all()
    r = Monitors.run(stores: [st], now: 1)
    assert Enum.find(r.rows, &(&1.prop == "NoKillMidTool")).status == :zero
    assert Enum.find(r.rows, &(&1.prop == "SingleDaemon")).status == :no_data
  end

  test "the flip gate sees every violating topic, not just the samples", %{store: {:conn, db} = st} do
    for i <- 1..8 do
      raw!(
        db,
        q("message", "m#{i}", topic: "t#{i}", data: %{"model_got" => 2}, owner: "session:a", seq: i, updated_ms: 1)
      )
    end

    r = Monitors.run(stores: [st], now: 1)
    row = Enum.find(r.rows, &(&1.prop == "AtMostOnceToModel"))
    assert row.count == 8 and length(row.samples) == 5
    refute Enum.any?(row.samples, &(&1.topic == "t8"))
    assert Monitors.blocking?("message", "t8", r)
    assert {:error, {:monitors, props}} = Monitors.allow?("message", "t8", "new", r)
    assert "AtMostOnceToModel" in props
    refute "AtMostOnceToModel" in Monitors.blocking("message", "t9", r)
  end

  test "a flip forward with no monitor result yet is refused, a rollback is not" do
    if Monitors.current() == nil do
      assert {:error, {:monitors, :no_result}} = Monitors.allow?("message", "t1", "new")
    end

    assert :ok = Monitors.allow?("message", "t1", "old")
  end

  test "Log.add never raises: no table, or a table whose owner died" do
    assert :ok = Log.add("NoKillMidTool", "t1", %{a: 1})

    {pid, ref} =
      spawn_monitor(fn ->
        :ok = Log.open(nil, 86_400_000)
        receive do: (:stop -> :ok)
      end)

    Process.sleep(20)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert :ok = Log.add("NoKillMidTool", "t1", %{a: 1})
    assert :ok = Monitors.breach("NoKillMidTool", "t1", %{a: 1})
  end
end
