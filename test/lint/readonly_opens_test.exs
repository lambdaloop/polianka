defmodule Polianka.Lint.ReadonlyOpensTest do
  # A read-only open that stays open holds a POSIX read lock on the
  # database: a topic node then cannot take topic.db (universal-fish,
  # 12-04, an agent kernel kept a connection for 14 hours). Every read-only
  # open in lib/ and scripts/ must close in the function that opens it
  # (an `after`, Sqlite3.close, .close() or contextlib.closing).
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  test "every read-only sqlite open in lib/ and scripts/ is closed where it is opened" do
    files =
      Path.wildcard(Path.join(@root, "lib/**/*.ex")) ++
        Path.wildcard(Path.join(@root, "scripts/**/*.py"))

    bad = Enum.flat_map(files, &unclosed(Path.relative_to(&1, @root), File.read!(&1)))
    assert bad == [], "read-only opens that are never closed: #{inspect(bad)}"
  end

  test "the scan flags an unclosed open and passes closed ones" do
    ex = """
    defmodule A do
      def leak(p) do
        {:ok, db} = Sqlite3.open(p, mode: :readonly)
        Sql.all(db, "SELECT 1", [])
      end

      def ok(p) do
        {:ok, db} = Sqlite3.open(p, mode: :readonly)
        Sql.all(db, "SELECT 1", [])
      after
        :ok
      end
    end
    """

    py = """
    def leak(p):
        c = sqlite3.connect(f"file:{p}?mode=ro", uri=True)
        return c.execute("select 1").fetchall()

    def ok(p):
        with contextlib.closing(sqlite3.connect(f"file:{p}?mode=ro", uri=True)) as c:
            return c.execute("select 1").fetchall()
    """

    assert unclosed("lib/a.ex", ex) == [{"lib/a.ex", 3}]
    assert unclosed("scripts/a.py", py) == [{"scripts/a.py", 2}]
  end

  # {file, line} of each read-only open whose function never closes it.
  defp unclosed(file, text) do
    lines = String.split(text, "\n")
    py? = String.ends_with?(file, ".py")

    lines
    |> Enum.with_index(1)
    |> Enum.filter(fn {l, i} -> open?(py?, l, Enum.slice(lines, i, 2)) end)
    |> Enum.reject(fn {_, i} -> closes?(py?, body(py?, lines, i)) end)
    |> Enum.map(fn {_, i} -> {file, i} end)
  end

  defp open?(true, l, _), do: l =~ "sqlite3.connect(" and l =~ "mode=ro"

  defp open?(false, l, next),
    do: l =~ "Sqlite3.open(" and Enum.any?([l | next], &(&1 =~ "readonly"))

  # The lines of the function around line i: from the def before it to the next def.
  defp body(py?, lines, i) do
    def? = if py?, do: ~r/^\s*def /, else: ~r/^\s*defp? /
    {before, rest} = Enum.split(lines, i - 1)
    head = before |> Enum.reverse() |> Enum.take_while(&(not (&1 =~ def?)))
    tail = rest |> tl() |> Enum.take_while(&(not (&1 =~ def?)))
    Enum.reverse(head) ++ [hd(rest) | tail]
  end

  defp closes?(true, body), do: Enum.any?(body, &(&1 =~ ".close()" or &1 =~ "closing("))
  defp closes?(false, body), do: Enum.any?(body, &(&1 =~ "Sqlite3.close(" or &1 =~ ~r/^\s*after\b/))
end
