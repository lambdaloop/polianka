defmodule Polianka.Studio.TurnsTest do
  use ExUnit.Case, async: true
  alias Polianka.Studio.Turns

  setup do
    repo = Path.join(System.tmp_dir!(), "pe-studio-#{System.unique_integer([:positive])}")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf(repo) end)
    g = fn args -> {_, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true) end
    g.(["init", "-q"])
    g.(["config", "user.email", "t@t"])
    g.(["config", "user.name", "t"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    g.(["add", "."])
    g.(["commit", "-qm", "init"])
    {:ok, repo: repo}
  end

  test "C29: a turn that changes files is recorded under a ref with its changed-files chip", %{repo: repo} do
    open = Turns.begin(repo)
    assert Turns.finish(repo, "s1", Turns.begin(repo)) == nil
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(repo, "b.txt"), "new\n")
    t = Turns.finish(repo, "s1", open)
    assert t["op"] == "changed" and t["n"] == 1 and t["ref"] == "refs/polianka/studio/s1/1"

    assert Enum.sort_by(t["files"], & &1["path"]) == [
             %{"path" => "a.txt", "status" => "M", "added" => 1, "deleted" => 0, "binary" => false},
             %{"path" => "b.txt", "status" => "A", "added" => 1, "deleted" => 0, "binary" => false}
           ]

    assert t["added"] == 2 and t["commits"] == false and t["patch"] =~ "+two"
    assert Turns.list(repo, "s1") == [1]
    {st, 0} = System.cmd("git", ["status", "--porcelain"], cd: repo)
    assert st =~ "?? b.txt"
  end

  test "B103: files with non-ASCII or quoted names are listed by their real name and undo restores them", %{repo: repo} do
    odd = ~s(caf\u00e9 "q".txt)
    File.write!(Path.join(repo, odd), "old\n")
    {_, 0} = System.cmd("git", ["add", "."], cd: repo)
    {_, 0} = System.cmd("git", ["commit", "-qm", "odd"], cd: repo)

    open = Turns.begin(repo)
    File.write!(Path.join(repo, odd), "old\nnew\n")
    File.write!(Path.join(repo, "d\u00e9j\u00e0.txt"), "x\n")
    t = Turns.finish(repo, "s2", open)

    assert t["files"] |> Enum.map(& &1["path"]) |> Enum.sort() == Enum.sort([odd, "d\u00e9j\u00e0.txt"])
    assert {:ok, %{"files" => files}} = Turns.undo(repo, "s2")
    assert length(files) == 2
    assert File.read!(Path.join(repo, odd)) == "old\n"
    refute File.exists?(Path.join(repo, "d\u00e9j\u00e0.txt"))
  end
end
