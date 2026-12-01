defmodule Mix.Tasks.Lint.FormatTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Lint.Format

  @inputs MapSet.new(["mix.exs", "lib/a.ex", "test/a_test.exs"])

  test "checks only the touched files the formatter reads" do
    assert Format.files(["lib/a.ex", "scripts/x.sh", "lib/gone.ex", "README.md", "test/a_test.exs"], @inputs) ==
             ["lib/a.ex", "test/a_test.exs"]

    assert Format.files(["scripts/x.sh"], @inputs) == []
  end

  test "a change to the formatter setup or a glob character in a path checks the whole tree" do
    for path <- ~w(mix.exs mix.lock pixi.toml pixi.lock .formatter.exs lib/sub/.formatter.exs lib/[x].ex) do
      assert Format.files(["lib/a.ex", path], @inputs) == :all, path
    end

    assert Format.files(["lib/a.ex"], :all) == :all
  end
end
