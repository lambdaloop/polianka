defmodule Polianka.Migrate.NoKillTest do
  # architecture §13.5: the migration never kills. It closes through the supervisor and waits. This scans every file of
  # lib/polianka/migrate/ for the ways to kill a process, and a mutation check proves the scan sees them.
  use ExUnit.Case, async: true

  @root Path.expand("../../lib/polianka/migrate", __DIR__)
  @patterns [
    ~r/\bpkill\b/,
    ~r/\bkill\b/,
    ~r/Process\.exit\([^)]*:kill/,
    ~r/System\.cmd\(\s*"(kill|pkill|killall)"/,
    ~r/:os\.cmd\([^)]*kill/,
    ~r/\bkillall\b/
  ]

  def offenses(text) do
    text
    |> String.split("\n")
    |> Enum.reject(&String.match?(&1, ~r/^\s*#/))
    |> Enum.flat_map(fn line -> for r <- @patterns, Regex.match?(r, line), do: line end)
    |> Enum.uniq()
  end

  test "no file under lib/polianka/migrate/ can kill anything" do
    files = Path.wildcard(Path.join(@root, "**/*.ex")) ++ [Path.expand("../../lib/polianka/migrate.ex", __DIR__)]
    assert length(files) >= 8

    for f <- files do
      comment_free = f |> File.read!() |> strip_docs()
      assert offenses(comment_free) == [], "#{f} mentions a kill: #{inspect(offenses(comment_free))}"
    end
  end

  test "the scan sees each way to kill (mutation check)" do
    for bad <- [
          ~s|System.cmd("kill", ["-9", pid])|,
          ~s|System.cmd("pkill", ["-f", x])|,
          ~s|Process.exit(pid, :kill)|,
          ~s|:os.cmd(~c"kill 9")|,
          ~s|run("killall beam")|
        ] do
      assert offenses("  " <> bad) != [], "scan missed: #{bad}"
    end

    assert offenses("  # we never kill anything") == []
    assert offenses("  Runtime.handle(rt, close)") == []
  end

  # moduledocs and docs may say "never kill": only code is scanned
  defp strip_docs(text), do: Regex.replace(~r/@(module)?doc """.*?"""|@(module)?doc "[^"\n]*"/s, text, "")
end
