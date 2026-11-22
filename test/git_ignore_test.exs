defmodule Polianka.GitIgnoreTest do
  use ExUnit.Case, async: true
  alias Polianka.GitIgnore

  test ".pi/** is ignored, lookalikes and code are not" do
    for p <- [".pi", ".pi/", ".pi/hub.json", "./.pi/rt/x.json"], do: assert(GitIgnore.ignored?(p), p)
    for p <- ["src/.pi/x", ".pipeline/a.ex", "lib/a.ex", "README.md", ""], do: refute(GitIgnore.ignored?(p), p)
    assert GitIgnore.reject([".pi/hub.json", "lib/a.ex", ".pi/"]) == ["lib/a.ex"]
    assert GitIgnore.pathspecs() == [":(exclude).pi"]
  end
end
