defmodule Polianka.LintConflictsTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Mix.Tasks.Lint.Conflicts

  # built from parts so this file carries no marker line itself
  @open String.duplicate("<", 7) <> " HEAD"
  @close String.duplicate(">", 7) <> " feature"

  test "finds a conflict marker left by a merge, with its line", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    f = Path.join(dir, "lib/a.ex")
    File.write!(f, "defmodule A do\n#{@open}\n  def a, do: 1\n=======\n  def a, do: 2\n#{@close}\nend\n")
    assert [{^f, 2, "<<<<<<< HEAD"}, {^f, 6, ">>>>>>> feature"}] = Conflicts.scan([Path.join(dir, "lib")])
  end

  test "a clean tree and an indented or quoted marker are not findings", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "b.ex"), "defmodule B do\n  @m \"#{@open}\"\n  # #{@close}\nend\n")
    assert Conflicts.scan([dir]) == []
  end

  test "the real lib, test and scripts trees carry no conflict marker" do
    assert Conflicts.scan(["lib", "test", "scripts"]) == []
  end
end
