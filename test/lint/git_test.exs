defmodule Polianka.Lint.GitTest do
  # changes the working directory, so it cannot run alongside other tests
  use ExUnit.Case, async: false
  alias Polianka.Lint.Git

  setup do
    dir = Path.join(System.tmp_dir!(), "lint-git-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    cwd = File.cwd!()
    File.cd!(dir)

    git!(["init", "-q"])
    git!(["config", "user.email", "lint@example.com"])
    git!(["config", "user.name", "lint"])
    File.write!("a.txt", "one\n")
    git!(["add", "a.txt"])
    git!(["commit", "-q", "-m", "init"])

    on_exit(fn ->
      File.cd!(cwd)
      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  defp git!(args) do
    {out, 0} = System.cmd("git", args, stderr_to_stdout: true)
    out
  end

  test "reading the diff leaves the checkout index unchanged" do
    # same content with a new mtime: a plain git diff would refresh and rewrite the index
    File.touch!("a.txt", {{2030, 1, 1}, {0, 0, 0}})
    index = Path.join(File.cwd!(), ".git/index")
    before = File.read!(index)

    assert [] = Git.changed_files("HEAD", "*.txt")
    assert [] = Git.added_lines("HEAD", "*.txt")

    assert File.read!(index) == before
    refute File.exists?(Path.join(File.cwd!(), ".git/index.lock"))
  end

  test "reports a modified file and its added lines" do
    File.write!("a.txt", "one\ntwo\n")

    assert ["a.txt"] = Git.changed_files("HEAD", "*.txt")
    assert [{"a.txt", "two"}] = Git.added_lines("HEAD", "*.txt")
  end

  test "touched files list a rename as a delete and an add, and untracked files" do
    git!(["mv", "a.txt", "c.txt"])
    File.write!("c.txt", "one\nthree\n")
    File.write!("b.txt", "new\n")

    assert Enum.sort(Git.touched_files("HEAD")) == ["a.txt", "b.txt", "c.txt"]
  end
end
