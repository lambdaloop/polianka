defmodule Polianka.Root.AuditTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.Audit

  @moduletag :tmp_dir

  defp repo(dir) do
    git = fn args -> {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true) end
    git.(["init", "-q"])
    File.write!(Path.join(dir, "a.ex"), "one\n")
    git.(["add", "a.ex"])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"])
    File.write!(Path.join(dir, "a.ex"), "two\n")
    File.write!(Path.join(dir, "new.ex"), "n\n")
    {patch, 0} = System.cmd("git", ["-C", dir, "diff", "--", "a.ex"])
    File.mkdir_p!(Path.join(dir, "dev/guards"))
    File.write!(Path.join(dir, "dev/guards/x.patch"), patch)
    Audit.card(["a.ex", "new.ex"], ["kid"], "dev/guards/x.patch", ["s_kid"]) |> Map.put("id", "a_1")
  end

  test "the card offers It's fine, Revert and Move to a worktree", %{tmp_dir: dir} do
    c = repo(dir)
    assert Enum.map(c["options"], & &1["id"]) == ~w(keep revert worktree)
    assert hd(c["options"])["label"] == "It's fine"
    assert c["takeaway"] =~ "a.ex"
  end

  test "It's fine keeps the changes; revert restores tracked and deletes new files", %{tmp_dir: dir} do
    c = repo(dir)
    assert %{"outcome" => "kept", "deliver" => d} = Audit.on_answer(dir, c, %{"option" => "keep", "actor" => "human"})
    assert d =~ "it's fine"
    assert File.read!(Path.join(dir, "a.ex")) == "two\n"
    assert File.exists?(Path.join(dir, "new.ex"))
    assert %{"outcome" => "ignored"} = Audit.on_answer(dir, c, %{"option" => "revert", "actor" => "agent"})
    assert %{"outcome" => "reverted"} = Audit.on_answer(dir, c, %{"option" => "revert", "actor" => "human"})
    assert File.read!(Path.join(dir, "a.ex")) == "one\n"
    refute File.exists?(Path.join(dir, "new.ex"))
  end

  test "revert refuses when a file changed again since the card, and keeps the later change", %{tmp_dir: dir} do
    c = repo(dir)
    File.write!(Path.join(dir, "a.ex"), "three\n")

    assert %{"outcome" => "refused", "deliver" => d} =
             Audit.on_answer(dir, c, %{"option" => "revert", "actor" => "human"})

    assert d =~ "files changed since the card"
    assert File.read!(Path.join(dir, "a.ex")) == "three\n"
    assert File.exists?(Path.join(dir, "new.ex"))
  end

  test "an answer with no actor is ignored", %{tmp_dir: dir} do
    c = repo(dir)
    assert %{"outcome" => "ignored"} = Audit.on_answer(dir, c, %{"option" => "revert"})
    assert File.read!(Path.join(dir, "a.ex")) == "two\n"
  end

  test "the manager may only revert the change: it never keeps it or moves it", %{tmp_dir: dir} do
    c = repo(dir)
    assert %{"outcome" => "ignored"} = Audit.on_answer(dir, c, %{"option" => "keep", "actor" => "manager"})
    assert %{"outcome" => "ignored"} = Audit.on_answer(dir, c, %{"option" => "worktree", "actor" => "manager"})
    assert File.read!(Path.join(dir, "a.ex")) == "two\n"
    assert %{"outcome" => "reverted"} = Audit.on_answer(dir, c, %{"option" => "revert", "actor" => "manager"})
    assert File.read!(Path.join(dir, "a.ex")) == "one\n"
    refute File.exists?(Path.join(dir, "new.ex"))
  end

  test "a missing patch refuses instead of checking out the paths", %{tmp_dir: dir} do
    c = repo(dir)
    File.rm!(Path.join(dir, "dev/guards/x.patch"))
    assert %{"outcome" => "refused"} = Audit.on_answer(dir, c, %{"option" => "worktree", "actor" => "human"})
    assert File.read!(Path.join(dir, "a.ex")) == "two\n"
  end
end
