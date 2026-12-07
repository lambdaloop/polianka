defmodule Polianka.Watches.Verdict do
  @moduledoc """
  The pure verdict of a job check (c11). `parse/1` reads the summary line of the job kind's check
  (`jobs <f>/<n> finished: active=<a> done=<d> exit=<e> lost=<l>`) and its `output ...: markers=...` lines
  (`Polianka.Watches.Scan`); `decide/2` turns that into `:running`, `:done` or `{:failed, why}`.

  NoFalseDone: `:done` needs every job known and finished cleanly (n > 0, active = 0, done = n, no exit or lost job)
  and, when outputs are watched, every output present, readable and free of failure markers, and every
  `files <dir>/<glob>: <n>/<count>` line (an outputs count) at its count. Anything else that
  has finished is `{:failed, why}`; an unreadable check is `{:unknown, why}` (never done).
  """

  @summary ~r/jobs (\d+)\/(\d+) finished: active=(\d+) done=(\d+) exit=(\d+) lost=(\d+)/
  @output ~r/^output (.+): markers=(\d+|missing|refused)(.*)$/m
  @files ~r/^files (.+): (?:(\d+)\/(\d+)|refused(.*))$/m

  @type obs :: %{
          total: non_neg_integer(),
          active: non_neg_integer(),
          done: non_neg_integer(),
          exit: non_neg_integer(),
          lost: non_neg_integer(),
          outputs: [{String.t(), non_neg_integer() | :missing | :refused, String.t()}],
          files: [{String.t(), non_neg_integer() | :refused, non_neg_integer() | String.t()}]
        }

  @doc "Parse a job check's stdout. `{:ok, obs}` or `{:error, why}`."
  def parse(stdout) when is_binary(stdout) do
    case Regex.run(@summary, stdout) do
      [_, _f, n, a, d, e, l] ->
        outs =
          for [_, p, m, rest] <- Regex.scan(@output, stdout) do
            {p, marker(m), String.trim(rest)}
          end

        {:ok,
         %{
           files: Enum.map(Regex.scan(@files, stdout), &files_line/1),
           total: String.to_integer(n),
           active: String.to_integer(a),
           done: String.to_integer(d),
           exit: String.to_integer(e),
           lost: String.to_integer(l),
           outputs: outs
         }}

      nil ->
        {:error, "no job summary in the check output"}
    end
  end

  def parse(_), do: {:error, "no check output"}

  defp files_line([_, p, "", "", why]), do: {p, :refused, String.trim(why)}
  defp files_line([_, p, have, need | _]), do: {p, String.to_integer(have), String.to_integer(need)}

  defp marker("missing"), do: :missing
  defp marker("refused"), do: :refused
  defp marker(n), do: String.to_integer(n)

  @doc "How many output lines (marker scans and file counts) a done verdict of the watch spec `s` needs."
  def want(s) when is_map(s), do: length(s["outputs"] || []) + if(is_map(s["files"]), do: 1, else: 0)

  @doc """
  The verdict for one observation. `want_outputs` is the number of outputs the watch scans (0: none); done needs
  that many clean output lines.
  """
  def decide(obs, want_outputs \\ 0)

  def decide({:error, why}, _), do: {:unknown, why}
  def decide({:ok, obs}, n), do: decide(obs, n)

  def decide(%{total: 0}, _), do: {:unknown, "no job known"}

  def decide(%{lost: l}, _) when l > 0, do: {:failed, "#{l} job(s) lost (not found)"}
  def decide(%{exit: e}, _) when e > 0, do: {:failed, "#{e} job(s) exited with an error"}
  def decide(%{active: a}, _) when a > 0, do: :running

  def decide(%{done: d, total: t}, _) when d != t, do: {:unknown, "#{d}/#{t} jobs done"}

  def decide(%{outputs: outs} = obs, want) do
    files = Map.get(obs, :files, [])

    bad =
      Enum.find_value(outs, fn
        {p, :missing, _} -> "output #{p} missing"
        {p, :refused, why} -> "output #{p} unreadable #{why}"
        {p, n, first} when n > 0 -> "output #{p}: #{n} failure marker(s) #{first}"
        _ -> nil
      end) ||
        Enum.find_value(files, fn
          {p, :refused, why} -> "outputs #{p} unreadable #{why}"
          {p, have, need} when have < need -> "only #{have}/#{need} outputs #{p} when the jobs ended"
          _ -> nil
        end)

    seen = length(outs) + length(files)

    cond do
      bad -> {:failed, bad}
      seen < want -> {:unknown, "#{seen}/#{want} outputs scanned"}
      true -> :done
    end
  end
end
