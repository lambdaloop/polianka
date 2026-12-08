defmodule Polianka.Records.MonitorsCoverageTest do
  # spec c13 "Live monitors" and "Coverage map", c14 s3 item 5: every recs.qnt property has a live monitor that
  # can fire. The :known_gap tests fail on main (see dev/sessions/records-build/build/verify-coverage.md).
  use ExUnit.Case, async: true

  alias Polianka.Records.{Monitors, Store}
  alias Polianka.Watches.Monitor, as: WatchMonitor

  @liveness ~w(CopyConverges DisplayCurrent SendsDelivered PageSaysDelivered CfgConverges OneRelease GrantConverges
    SessionRuns LandsRecorded NoLostLand RequestsResolve ManagerSeesOutcome CardResolves TuiWorks CloseStopsAll
    QuarantineCleared ChildRuns TaskResolves ScheduleFires PruneDone MovedRuns WatchResolves TuiCurrent)

  # record monitors read these seen fields; a field no writer in lib/ sets makes its monitor vacuous
  # NoFalseDone reads "outcome", a key other lib modules use, so it is checked by behaviour below
  @fields [
    {"CopyFromHome", "extra"},
    {"CopyIsPrefix", "prefix"},
    {"NoDupRows", "dups"},
    {"SingleDaemon", "daemons"},
    {"OneInstallEach", "installs"},
    {"OneHome", "running_on"}
  ]

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    %{store: {:conn, db}}
  end

  defp lib_sources do
    for f <- Path.wildcard("lib/**/*.ex"), f != "lib/polianka/records/monitors.ex", into: %{}, do: {f, File.read!(f)}
  end

  test "the monitor table has one row per recs.qnt safety property" do
    safety = Monitors.props() -- ~w(SeenNotAboveWanted FinalNeverChanges DeadlineHasReason EffectKeyOnce
      ValidShape NoSilentRun)

    assert length(safety) == 31
  end

  @tag :known_gap
  test "every liveness property has a monitor row" do
    assert @liveness -- Monitors.props() == []
  end

  @tag :known_gap
  test "every breach or cards property is reported or watched somewhere in lib" do
    src = lib_sources() |> Map.values() |> Enum.join("\n")

    missing =
      for %{source: s, prop: p} <- Monitors.checks(),
          s in [:breach, :cards],
          not Regex.match?(~r/(breach|watch)\(\s*\[?[^)]*"#{p}"/, src),
          do: p

    assert missing == []
  end

  @tag :known_gap
  test "every seen field a record monitor reads is written by some lib module" do
    src = lib_sources() |> Map.values() |> Enum.join("\n")
    missing = for {p, f} <- @fields, not String.contains?(src, ~s("#{f}" =>)), do: {p, f}
    assert missing == []
  end

  @tag :known_gap
  test "NoFalseDone: the live monitor flags a done the watch monitor flags", %{store: store} do
    {:ok, _} = Store.want(store, "session:s1", "watch", "a", topic: "t1", owner: "node:t1", data: %{"spec" => %{}})
    bad = "jobs 1/1 finished: active=0 done=1 exit=0 lost=0\noutput /l: markers=2"
    data = %{"ended" => true, "typed" => "job", "out" => bad, "outputs" => 1, "verdict" => "done", "wake" => true}
    {:ok, _} = Store.see(store, "node:t1", "watch", "a", seen_version: 1, state: "done", reason: "done", data: data)

    assert [%{id: "a"}] = WatchMonitor.no_false_done(store)
    assert [_] = Monitors.check("NoFalseDone", Store.list(store), %{})
  end
end
