defmodule Polianka.HotLoad.ScriptTest do
  @moduledoc "Script-level dry run of scripts/hot-reload.sh's post-load watch (touches no node)."
  use ExUnit.Case, async: true

  defp run(lines, health) do
    dir = Path.join(System.tmp_dir!(), "hr_dry_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    ev = Path.join(dir, "events.tsv")
    File.write!(ev, Enum.map_join(lines, "", fn {l, t} -> "#{l}\t#{t}\n" end))
    log = Path.join(dir, "hr.log")

    {out, rc} =
      System.cmd("bash", ["scripts/hot-reload.sh", "--watch-seconds", "1", "--dry-run-watch", ev],
        env: [{"HOT_RELOAD_SIM_HEALTH", health}, {"HOT_RELOAD_WATCH_STEP", "0"}, {"HOT_RELOAD_LOG", log}],
        stderr_to_stdout: true
      )

    {rc, out, File.read!(log)}
  end

  @tag timeout: 120_000
  test "clean watch keeps the load" do
    {rc, out, _} = run([{:info, "fine"}], "true")
    assert rc == 0, out
    assert out =~ "post-load watch: clean"
  end

  @tag timeout: 120_000
  test "a BadFunctionError after the load falls back to a restart and logs why" do
    {rc, out, log} = run([{:error, "** (BadFunctionError) function #Function<1.2/1 in Polianka.X> is invalid"}], "true")
    assert rc == 3, out
    assert log =~ "restart needed: post-load watch:" and log =~ "BadFunctionError"
  end

  @tag timeout: 120_000
  test "unhealthy node falls back to a restart" do
    {rc, _, log} = run([], "false")
    assert rc == 3
    assert log =~ "health check failed"
  end
end
