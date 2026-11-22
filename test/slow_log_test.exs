defmodule Polianka.SlowLogTest do
  use ExUnit.Case, async: false
  alias Polianka.SlowLog

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-slow-#{System.unique_integer([:positive])}")
    name = :"slow_log_#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir, name: name}
  end

  defp lines(f), do: (case File.read(f) do {:ok, s} -> s |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1); _ -> [] end)

  test "only calls over their threshold are logged and counted", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name})
    :telemetry.execute([:polianka, :guard, :gate], %{us: 49_000}, %{kind: :plain})
    :telemetry.execute([:polianka, :guard, :gate], %{us: 51_000}, %{kind: :tracked})
    :telemetry.execute([:polianka, :store, :commit], %{us: 499_000, reqs: 1}, %{})
    :telemetry.execute([:polianka, :store, :commit], %{us: 600_000, reqs: 3}, %{})
    :telemetry.execute([:polianka, :git], %{ms: 1_999}, %{cmd: "status", status: 0})
    :telemetry.execute([:polianka, :git], %{ms: 2_500}, %{cmd: "worktree", status: 0})
    :telemetry.execute([:polianka, :turn_call], %{ms: 900}, %{call: :send_message})
    :telemetry.execute([:polianka, :turn_call], %{ms: 1_200}, %{call: :send_message})
    SlowLog.sync(name)
    assert SlowLog.counts(name) == %{gate: 1, commit: 1, git: 1, turn_call: 1}
    ls = lines(Path.join(dir, "slow.log"))
    assert Enum.map(ls, & &1["kind"]) == ~w(gate commit git turn_call)
    assert Enum.map(ls, & &1["ms"]) == [51.0, 600.0, 2500.0, 1200.0]
    assert Enum.map(ls, & &1["threshold_ms"]) == [50, 500, 2000, 1000]
    assert hd(ls)["meta"] == %{"kind" => "tracked"}
    assert Enum.at(ls, 2)["meta"] == %{"cmd" => "worktree", "status" => 0}
  end

  test "real turn-path call: a slow Session.Server call emits :turn_call", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name, thresholds: %{turn_call: -1}})
    # no such session: the call exits, the duration is still reported
    catch_exit(Polianka.Session.Server.answer("no-such-session-#{name}", "x"))
    SlowLog.sync(name)
    assert SlowLog.counts(name).turn_call == 1
    assert [%{"kind" => "turn_call", "meta" => %{"call" => "answer"}}] = lines(Path.join(dir, "slow.log"))
  end

  test "rotates at max_bytes and keeps 2 old files", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name, max_bytes: 1_000})
    for i <- 1..60, do: :telemetry.execute([:polianka, :git], %{ms: 3_000 + i}, %{cmd: "fetch", status: 0})
    SlowLog.sync(name)
    assert SlowLog.counts(name).git == 60
    files = File.ls!(dir) |> Enum.sort()
    assert files == ~w(slow.log slow.log.1 slow.log.2)
    for f <- files, do: assert(File.stat!(Path.join(dir, f)).size <= 1_000)
    # newest entries are in slow.log, the oldest were dropped
    assert List.last(lines(Path.join(dir, "slow.log")))["ms"] == 3060.0
    all = Enum.flat_map(~w(slow.log.2 slow.log.1 slow.log), &lines(Path.join(dir, &1)))
    assert length(all) < 60
    assert Enum.map(all, & &1["ms"]) == Enum.sort(Enum.map(all, & &1["ms"]))
  end

  test "handlers detach when the log stops", %{dir: dir, name: name} do
    pid = start_supervised!({SlowLog, dir: dir, name: name})
    assert Enum.any?(:telemetry.list_handlers([:polianka, :git]), &(&1.id == {SlowLog, name}))
    stop_supervised!(SlowLog)
    refute Process.alive?(pid)
    refute Enum.any?(:telemetry.list_handlers([:polianka, :git]), &(&1.id == {SlowLog, name}))
  end
end
