defmodule Mix.Tasks.Lint.Robust do
  @shortdoc "Fails when a file has more fragile constructs than its baseline allows"
  @moduledoc """
  `mix lint.robust`: counts fragile constructs per file under `lib/` and compares them with
  `lint/robust_baseline.exs`. A land may lower a count, never raise it; a file missing from the baseline
  has an allowance of zero.

  Rules: `infinity` (`:infinity` timeouts), `sleep` (`Process.sleep`), `spawn` (`Task.start`, `Task.start_link`,
  `spawn`, `spawn_link` outside a supervisor), `call_no_timeout` (`GenServer.call/2`), `rescue_silent`
  (`rescue _` or `catch _, _` with no `Logger` call in the next lines) and `file_write` (`File.write` outside
  `Polianka.Persist`).

  `--write-baseline` rewrites the baseline from today's counts (use it to ratchet down after removing some).
  """
  use Mix.Task

  @baseline "lint/robust_baseline.exs"
  @rules ~w(infinity sleep spawn call_no_timeout rescue_silent file_write)a

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [write_baseline: :boolean])
    now = scan("lib")

    if opts[:write_baseline] do
      File.mkdir_p!(Path.dirname(@baseline))
      File.write!(@baseline, render(now))
      Mix.shell().info("lint.robust: wrote #{@baseline} (#{map_size(now)} file(s))")
    else
      base = read_baseline()
      bad = compare(now, base)
      for {file, rule, was, is} <- bad, do: Mix.shell().error("#{file}: #{rule} #{is} > baseline #{was}")

      case bad do
        [] ->
          Mix.shell().info("lint.robust ok (#{total(now)} baselined construct(s) in #{map_size(now)} file(s))")

        _ ->
          Mix.raise(
            "lint.robust: #{length(bad)} count(s) above lint/robust_baseline.exs; remove the construct or justify it with a supervisor, a timeout or a log line"
          )
      end
    end
  end

  @doc "`[{file, rule, baseline, now}]` for every count above its baseline."
  def compare(now, base) do
    for {file, counts} <- Enum.sort(now),
        {rule, n} <- Enum.sort(counts),
        n > get_in(base, [file, rule]) |> Kernel.||(0) do
      {file, rule, get_in(base, [file, rule]) || 0, n}
    end
  end

  @doc "`%{file => %{rule => count}}` for the `.ex` files under `dir`, zero counts left out."
  def scan(dir) do
    for {file, src} <- Polianka.Lint.Files.read!(Path.wildcard(Path.join(dir, "**/*.ex"))),
        counts = count(src, file),
        counts != %{},
        into: %{} do
      {file, counts}
    end
  end

  @doc "`%{rule => count}` for one source string (comment lines are ignored). `file` only decides the Persist exemption."
  def count(src, file \\ "x.ex") do
    lines = src |> String.split("\n") |> Enum.map(&strip_comment/1)

    counts = %{
      infinity: matches(lines, ~r/:infinity\b/),
      sleep: matches(lines, ~r/\bProcess\.sleep\(/),
      spawn: matches(lines, ~r/\b(Task\.start(_link)?|spawn(_link)?)\(/),
      call_no_timeout: call_no_timeout(Enum.join(lines, "\n")),
      rescue_silent: rescue_silent(lines),
      file_write: if(String.contains?(file, "/persist"), do: 0, else: matches(lines, ~r/\bFile\.write!?\(/))
    }

    Map.reject(counts, fn {_, n} -> n == 0 end)
  end

  defp strip_comment(line), do: if(String.match?(line, ~r/^\s*#/), do: "", else: line)

  defp matches(lines, re), do: lines |> Enum.map(&length(Regex.scan(re, &1))) |> Enum.sum()

  # GenServer.call(server, request) with exactly two top-level arguments
  defp call_no_timeout(src) do
    parts = String.split(src, "GenServer.call(")

    parts
    |> tl()
    |> Enum.count(fn rest -> top_level_args(rest) == 2 end)
  end

  defp top_level_args(rest), do: args(String.graphemes(rest), 0, 1, false)

  defp args([], _, n, _), do: n
  defp args([")" | _], 0, n, _), do: n
  defp args([c | t], d, n, _) when c in ["(", "[", "{"], do: args(t, d + 1, n, false)
  defp args([c | t], d, n, _) when c in [")", "]", "}"], do: args(t, d - 1, n, false)
  defp args(["," | t], 0, n, _), do: args(t, 0, n + 1, false)
  defp args(["\"" | t], d, n, _), do: args(skip_string(t), d, n, false)
  defp args([_ | t], d, n, s), do: args(t, d, n, s)

  defp skip_string(["\\", _ | t]), do: skip_string(t)
  defp skip_string(["\"" | t]), do: t
  defp skip_string([_ | t]), do: skip_string(t)
  defp skip_string([]), do: []

  @silent ~r/\brescue\s+_\s*(->|\n)|\brescue\s*\n\s*_\s*->|\bcatch\s+_\s*,\s*_\s*(->|\n)|\bcatch\s*\n\s*_\s*,\s*_\s*->/

  defp rescue_silent(lines) do
    src = Enum.join(lines, "\n")

    @silent
    |> Regex.scan(src, return: :index)
    |> Enum.count(fn [{at, len} | _] ->
      after_it = binary_part(src, at + len, min(byte_size(src) - at - len, 400))
      near = after_it |> String.split("\n") |> Enum.take(4) |> Enum.join("\n")
      not String.contains?(near, "Logger.")
    end)
  end

  defp total(now), do: now |> Map.values() |> Enum.flat_map(&Map.values/1) |> Enum.sum()

  defp read_baseline do
    case File.read(@baseline) do
      {:ok, text} -> text |> Code.eval_string() |> elem(0)
      _ -> Mix.raise("lint.robust: #{@baseline} missing, run mix lint.robust --write-baseline")
    end
  end

  defp render(now) do
    body =
      for {file, counts} <- Enum.sort(now) do
        inner = for r <- @rules, n = counts[r], do: "#{r}: #{n}"
        "  #{inspect(file)} => %{#{Enum.join(inner, ", ")}}"
      end

    "# Fragile constructs per file (mix lint.robust). A land may lower a count, never raise it:\n" <>
      "# ratchet down with `mix lint.robust --write-baseline` after removing some.\n%{\n" <>
      Enum.join(body, ",\n") <> "\n}\n"
  end
end
