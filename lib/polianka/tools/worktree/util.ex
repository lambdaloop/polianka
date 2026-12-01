defmodule Polianka.Tools.Worktree.Util do
  @moduledoc """
  Shared helpers for the worktree tool modules: the `fail/2` raiser and small git, string and formatting helpers.
  """

  alias Polianka.Tools.Worktree.Fail
  alias Polianka.Tools.Worktree.LineSink
  alias Polianka.Worktrees.Git

  @long 600_000

  @doc false
  def fail(code, msg), do: raise(Fail, code: code, message: msg)

  # runs `cmd` in `dir`; with `log` (a path) the full output is kept there whatever the result (a gate log);
  # `on_line` (nil or a 1-arity fun) gets each output line as it arrives (LineSink)
  @doc false
  def run_check(cmd, dir, timeout \\ 120_000, log \\ nil, on_line \\ nil) do
    run_out(["sh", ["-c", cmd]], dir, timeout, log, on_line)
  end

  @doc false
  def run_argv([cmd | args], dir, timeout, log \\ nil, on_line \\ nil) do
    run_out([cmd, args], dir, timeout, log, on_line)
  end

  defp run_out([cmd, args], dir, timeout, log, on_line) do
    sink = LineSink.new(on_line)
    {out, status} = MuonTrap.cmd(cmd, args, cd: dir, stderr_to_stdout: true, timeout: timeout, into: sink)
    outcome(log, out, status)
  end

  # keeps the full output in `log` (when given) whatever the result, then maps the exit status
  defp outcome(log, out, status) do
    keep(log, out)

    case status do
      0 -> :ok
      :timeout -> {:error, " (timed out)", out}
      code -> {:error, " (exit #{code})", out}
    end
  end

  # a failed write leaves no log file; it never changes the land's result
  defp keep(nil, _out), do: :ok

  defp keep(log, out) do
    _ = File.mkdir_p(Path.dirname(log))
    _ = Polianka.Persist.Raw.write(:log, log, out)
    :ok
  end

  @doc false
  def tail(out), do: out |> String.trim() |> String.split("\n") |> Enum.take(-25) |> Enum.join("\n")

  # ------------------------------------------------------------------ helpers

  @doc false
  def gitok!(dir, args, code \\ "git_failed") do
    case Git.run(dir, args, timeout: @long) do
      {:ok, o} -> String.trim(o)
      {:error, e} -> fail(code, detail(e))
    end
  end

  @doc false
  def ancestor?(repo, a, b), do: match?({:ok, 0, _}, Git.code(repo, ["merge-base", "--is-ancestor", a, b]))

  @doc false
  def count(repo, range) do
    case Git.run(repo, ["rev-list", "--count", range]) do
      {:ok, o} ->
        case Integer.parse(String.trim(o)) do
          {n, _} -> n
          _ -> 0
        end

      _ ->
        0
    end
  end

  @doc false
  def shortstat(dir, refs) do
    case Git.run(dir, ["diff", "--shortstat" | refs], timeout: @long) do
      {:ok, o} -> parse_shortstat(o)
      _ -> %{files: 0, ins: 0, del: 0}
    end
  end

  @doc false
  def parse_shortstat(s) do
    n = fn re ->
      case Regex.run(re, s) do
        [_, d] -> String.to_integer(d)
        _ -> 0
      end
    end

    %{files: n.(~r/(\d+) files? changed/), ins: n.(~r/(\d+) insertions?\(\+\)/), del: n.(~r/(\d+) deletions?\(-\)/)}
  end

  @doc false
  def slug?(s, max),
    do:
      is_binary(s) and s != "" and String.length(s) <= max and Regex.match?(~r/^[a-z0-9][a-z0-9._-]*$/, s) and
        not String.contains?(s, "..")

  @doc false
  def detail({:exit, c, out}) do
    case first_lines(out, 4) do
      "" -> "git exited with status #{c} and printed nothing"
      text -> text
    end
  end

  def detail(:timeout), do: "timed out"

  def detail(:lock_timeout),
    do: "another git operation still holds this checkout's lock (waited 60 s); retry in a moment"

  def detail(other), do: "git failed: #{inspect(other, limit: 10)}"

  @doc false
  def first_lines(out, n), do: to_string(out) |> String.trim() |> String.split("\n") |> Enum.take(n) |> Enum.join(" | ")

  @doc false
  def short(nil), do: ""
  def short(sha), do: String.slice(sha, 0, 10)
  @doc false
  def pl(1), do: ""
  def pl(_), do: "s"
  @doc false
  def s(nil), do: ""
  def s(v), do: to_string(v)

  @doc false
  def smap(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  @doc false
  def safe(f) do
    f.()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end
end
