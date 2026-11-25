defmodule Mix.Tasks.Lint.SizeTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Lint.Size

  # a module with one function of `n` lines (def line, n-3 body lines, x, end line)
  defp mod(n, name \\ "run") do
    body = for i <- 1..(n - 3), do: "    _ = #{i}\n"
    "defmodule Fix do\n  def #{name}(x) do\n#{body}    x\n  end\nend\n"
  end

  test "a new 41-line function fails" do
    assert [{"f.ex", 2, "Fix.run/1", 42}] = Size.check(nil, mod(42), "f.ex") |> Enum.reject(&(elem(&1, 2) == "Fix"))
    assert [{_, _, "Fix.run/1", 41}] = Size.check(nil, mod(41), "f.ex")
  end

  test "a 40-line function passes" do
    assert Size.check(nil, mod(40), "f.ex") == []
  end

  test "an old untouched 41-line function passes" do
    assert Size.check(mod(41), mod(41) <> "\n# comment\n", "f.ex") == []
  end

  test "an old function that grew over the limit fails" do
    assert [{_, _, "Fix.run/1", 42}] = Size.check(mod(41), mod(42), "f.ex")
  end

  test "an old long function that shrank passes" do
    assert Size.check(mod(60), mod(50), "f.ex") == []
  end

  test "clauses of one function count together" do
    clause = fn n -> for i <- 1..20, do: "  def f(#{n}) do\n    _ = #{i}\n    :ok\n  end\n" end
    src = "defmodule Fix do\n" <> Enum.join(clause.(1)) <> "end\n"
    assert [{_, 2, "Fix.f/1", n}] = Size.check(nil, src, "f.ex")
    assert n == 80
  end

  test "a module growing from 801 to 802 lines fails, 800 passes, 801 untouched passes" do
    big = fn n -> "defmodule Big do\n" <> String.duplicate("  @a 1\n", n - 2) <> "end\n" end
    assert [{_, 1, "Big", 802}] = Size.check(big.(801), big.(802), "f.ex")
    assert Size.check(nil, big.(800), "f.ex") == []
    assert Size.check(big.(801), big.(801), "f.ex") == []
    assert [{_, 1, "Big", 801}] = Size.check(nil, big.(801), "f.ex")
  end

  test "one-line functions and unparsable files are fine" do
    assert Size.check(nil, "defmodule A do\n  def a, do: 1\nend\n", "f.ex") == []
    assert Size.check(nil, "defmodule A do", "f.ex") == []
  end
end
