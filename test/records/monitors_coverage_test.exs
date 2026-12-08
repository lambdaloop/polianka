defmodule Polianka.Records.MonitorsCoverageTest do
  # spec c13 "Live monitors" and "Coverage map", c14 s3 item 5: every recs.qnt property has a live monitor that
  # can fire (map: dev/sessions/records-build/build/verify-coverage.md).
  use ExUnit.Case, async: true

  alias Polianka.Records.{Monitors, Requests, Store}
  alias Polianka.Records.Requests.Adhoc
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
    safety = (Monitors.props() -- @liveness) -- ~w(SeenNotAboveWanted FinalNeverChanges DeadlineHasReason EffectKeyOnce
      ValidShape NoSilentRun)

    assert length(safety) == 31
  end

  test "every liveness property has a monitor row" do
    assert @liveness -- Monitors.props() == []
  end

  test "every breach or cards property is reported or watched somewhere in lib" do
    src = lib_sources() |> Map.values() |> Enum.join("\n")

    missing =
      for %{source: s, prop: p} <- Monitors.checks(),
          s in [:breach, :cards],
          not Regex.match?(~r/(breach|watch)\(\s*\[?[^)]*"#{p}"/, src),
          do: p

    assert missing == []
  end

  test "every seen field a record monitor reads is written by some lib module" do
    src = lib_sources() |> Map.values() |> Enum.join("\n")
    missing = for {p, f} <- @fields, not Regex.match?(~r/"#{f}"\s*(=>|,)/, src), do: {p, f}
    assert missing == []
  end

  test "NoFalseDone: the live monitor flags a done the watch monitor flags", %{store: store} do
    {:ok, _} = Store.want(store, "session:s1", "watch", "a", topic: "t1", owner: "node:t1", data: %{"spec" => %{}})
    bad = "jobs 1/1 finished: active=0 done=1 exit=0 lost=0\noutput /l: markers=2"
    data = %{"ended" => true, "typed" => "job", "out" => bad, "outputs" => 1, "verdict" => "done", "wake" => true}
    {:ok, _} = Store.see(store, "node:t1", "watch", "a", seen_version: 1, state: "done", reason: "done", data: data)

    assert [%{id: "a"}] = WatchMonitor.no_false_done(store)
    assert [_] = Monitors.check("NoFalseDone", Store.list(store), %{})
  end

  describe "liveness deadline monitors" do
    @hour 3_600_000

    test "a request still open past the bound is late, a final one is not", %{store: store} do
      {:ok, _} = Adhoc.submit(store, "session:s1", "t1", "A1", %{"action" => "x"})
      {:ok, _} = Adhoc.submit(store, "session:s1", "t1", "A2", %{"action" => "x"})
      {:ok, _} = Store.advance(store, "node:t1", "adhoc", "A2", "done", %{})
      recs = Store.list(store)

      assert Monitors.late(recs, %{now: System.system_time(:millisecond)}) == []

      late = Monitors.late(recs, %{now: System.system_time(:millisecond) + @hour})
      assert [%{id: "A1"}] = for(%{prop: "RequestsResolve"} = v <- late, do: v)
      assert [%{id: "A1"}] = for(%{prop: "CardResolves"} = v <- late, do: v)
    end

    test "a wanted half unanswered past the bound is late until the seen half answers it", %{store: store} do
      {:ok, w} =
        Store.want(store, "hub", "session_run", "s1", topic: "t1", owner: "node:t1", data: %{"run" => "running"})

      later = %{now: System.system_time(:millisecond) + @hour}

      assert ["SessionRuns", "CloseStopsAll"] -- props(Monitors.late(Store.list(store), later)) == []

      {:ok, _} =
        Store.see(store, "node:t1", "session_run", "s1",
          seen_version: w.version,
          state: "ok",
          reason: "applied",
          data: %{}
        )

      assert Monitors.late(Store.list(store), later) == []
    end

    test "late rows are shown but never block a switch", %{store: store} do
      {:ok, _} = Adhoc.submit(store, "session:s1", "t1", "A1", %{"action" => "x"})
      late = Monitors.late(Store.list(store), %{now: System.system_time(:millisecond) + @hour})
      rows = for p <- props(late), do: %{prop: p, status: :nonzero, source: :liveness, kinds: :all, lane: "0"}

      assert rows != [] and Monitors.blocking("adhoc", "t1", %{rows: rows}) == []
    end
  end

  describe "ChildStopsFirst" do
    test "closing a topic cancels the deepest request first, at any depth", %{store: store} do
      {:ok, _} = Adhoc.submit(store, "session:s1", "t1", "P", %{"action" => "x"})
      {:ok, _} = Adhoc.submit(store, "session:s1", "t1", "C", %{"action" => "x"}, parent: "adhoc:P")
      {:ok, _} = Adhoc.submit(store, "session:s1", "t1", "G", %{"action" => "x"}, parent: "adhoc:C")

      assert Requests.close_topic(store, "node:t1", "t1") == ["adhoc:G", "adhoc:C", "adhoc:P"]
    end
  end

  defp props(vs), do: vs |> Enum.map(& &1.prop) |> Enum.uniq()
end
