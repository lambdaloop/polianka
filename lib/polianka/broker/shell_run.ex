defmodule Polianka.Broker.ShellRun do
  @moduledoc """
  Shell runs for `hub_run_approved`. A `sh`, `bash` or `dash` run stops at its first failing step and
  reports that step's exit code (`strict/1`, added at exec time only: the card, grants and the stored
  request keep the argv the caller sent). A detached or background launch is refused before any card
  (`detached/2`): the runner kills a run's process group as soon as its command returns, so the job
  dies or runs unseen, and its log is lost.
  """

  @shells ~w(sh bash dash)
  @script_cap 64 * 1024
  @background ~r/(?<![&>|<])&(?![&>])/

  @detached_reason "detached or background runs are refused: the runner kills the process group when the " <>
                     "run's command returns, so the job dies or runs unseen. Run it in the foreground, join " <>
                     "background jobs with wait"

  @doc "True when argv runs a POSIX shell (`sh`, `bash` or `dash`, matched by basename)."
  def shell?([prog | _]) when is_binary(prog), do: Path.basename(prog) in @shells
  def shell?(_), do: false

  @doc """
  The argv to exec: a shell gets `-e` after the program, so the first failing step ends the run with its
  exit code, and bash also `-o pipefail`. A shell that already sets `-e` is left alone. Other argv is returned
  unchanged.
  """
  def strict([prog | rest] = argv) do
    cond do
      not shell?(argv) -> argv
      errexit?(rest) -> argv
      Path.basename(prog) == "bash" -> [prog, "-e", "-o", "pipefail" | rest]
      true -> [prog, "-e" | rest]
    end
  end

  def strict(argv), do: argv

  @doc """
  The refusal reason when argv launches a detached or background job, else nil. Checks `setsid` as the
  program, and for a shell the `-c` text (or its script file under `cwd`) for a background `&` with no
  `wait`, or for `setsid`. Quoted text and `&&`, `>&`, `&>`, `2>&1` do not count.
  """
  def detached(argv, cwd) do
    if launches_detached?(argv, cwd), do: @detached_reason <> Polianka.Scheduler.words().detached_tail
  end

  @doc """
  A note for the output tail when a shell run exits non-zero: the run stopped at its first failing step, so
  later steps did not run. Empty when the run passed, timed out, or is not a shell run.
  """
  def stop_note(argv, code) do
    if is_integer(code) and code != 0 and shell?(argv) do
      "\n[broker: the run stopped at its first failing step (exit #{code}); later steps did not run]"
    else
      ""
    end
  end

  defp launches_detached?([prog | _] = argv, cwd) when is_binary(prog) do
    cond do
      Path.basename(prog) == "setsid" -> true
      shell?(argv) -> detached_text?(shell_text(tl(argv), cwd))
      true -> false
    end
  end

  defp launches_detached?(_argv, _cwd), do: false

  defp detached_text?(text) do
    code = Regex.replace(~r/'[^']*'|"[^"]*"/, text, " ")

    Regex.match?(~r/\bsetsid\b/, code) or
      (Regex.match?(@background, code) and not Regex.match?(~r/\bwait\b/, code))
  end

  # the `-c` string (also in a flag group such as -ec), else the script file's text (first non-option
  # argument, read under cwd)
  defp shell_text(args, cwd) do
    case Enum.drop_while(args, &(not Regex.match?(~r/^-[A-Za-z]*c[A-Za-z]*$/, &1))) do
      [_flags, script | _] ->
        script

      _ ->
        case Enum.find(args, &(not Regex.match?(~r/^-[A-Za-z]+$/, &1))) do
          nil -> ""
          file -> read_script(Path.expand(file, cwd || "/"))
        end
    end
  end

  defp read_script(path) do
    case File.read(path) do
      {:ok, bin} -> binary_part(bin, 0, min(byte_size(bin), @script_cap))
      _ -> ""
    end
  end

  defp errexit?(rest) do
    rest
    |> Enum.take_while(&Regex.match?(~r/^-[A-Za-z]+$/, &1))
    |> Enum.any?(&String.contains?(&1, "e"))
  end
end
