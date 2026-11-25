defmodule Polianka.Actions.RunnerLeakTest do
  @moduledoc """
  An action must not leave processes behind: no sleep that outlives it, no wrapper shell
  that waits on a stderr fifo held by a leftover child. Each test uses a unique sleep
  length as a marker and counts the live processes that carry it.
  """
  use ExUnit.Case, async: false
  alias Polianka.Actions.Runner

  @tag timeout: 60_000
  test "a background sleep holding stderr does not hold the action, and is gone after it" do
    m = marker()
    on_exit(fn -> kill_marked(m) end)
    t0 = System.monotonic_time(:millisecond)

    res =
      Runner.default_exec(["/bin/sh", "-c", "sleep #{m} & echo done"], %{
        cwd: System.tmp_dir!(),
        timeout_ms: 20_000
      })

    elapsed = System.monotonic_time(:millisecond) - t0
    assert res.code == 0
    assert res.stdout =~ "done"
    assert elapsed < 5_000, "action held for #{elapsed} ms by a leftover child"
    assert_no_leftovers(m)
  end

  @tag timeout: 60_000
  test "a timed-out action whose leader ignores TERM leaves no sleep or wrapper shell after stop" do
    m = marker()
    on_exit(fn -> kill_marked(m) end)

    res =
      Runner.default_exec(["/bin/sh", "-c", "trap '' TERM; sleep #{m} & sleep #{m}"], %{
        cwd: System.tmp_dir!(),
        timeout_ms: 500
      })

    assert res.timed_out
    # muontrap returns at once on timeout; the wrapper then sends TERM, waits 3 s and KILLs
    assert_no_leftovers(m, 10_000)
  end

  defp marker, do: Integer.to_string(600_000_000 + System.unique_integer([:positive]))

  # Processes whose command line carries the marker. A zombie or a reaped process has an
  # empty command line, so it is not counted. A killed process may still be dying for a
  # moment, so the count is polled for up to `wait_ms` before it fails.
  defp assert_no_leftovers(m, wait_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    procs = wait_for_none(m, deadline)
    assert procs == [], "leftover processes after the action returned: #{inspect(procs)}"
  end

  defp wait_for_none(m, deadline) do
    case marked(m) do
      [] ->
        []

      procs ->
        if System.monotonic_time(:millisecond) >= deadline do
          procs
        else
          Process.sleep(50)
          wait_for_none(m, deadline)
        end
    end
  end

  defp marked(m) do
    "/proc"
    |> File.ls!()
    |> Enum.filter(&(&1 =~ ~r/^\d+$/))
    |> Enum.flat_map(fn pid ->
      cmd = cmdline(pid)
      if is_binary(cmd) and String.contains?(cmd, m), do: [{pid, cmd}], else: []
    end)
  end

  defp cmdline(pid) do
    case File.read("/proc/#{pid}/cmdline") do
      {:ok, c} -> String.replace(c, <<0>>, " ")
      _ -> nil
    end
  end

  defp kill_marked(m) do
    for {pid, _} <- marked(m), do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
  end
end
