defmodule Polianka.Guard.PolicyWritesRepoTest do
  use ExUnit.Case, async: true
  alias Polianka.Guard
  alias Polianka.Guard.Policy

  # a real launch hands the gate absolute write roots plus the session's checkout
  @repo "/work/proj/dev/worktrees/w1"

  defp policy(extra \\ %{}),
    do: Map.merge(%{writes: [@repo, "/data/out"], repo: @repo, home: "/home/u"}, extra)

  # a fake world: nothing exists, so no path is rewritten by a symlink of this machine
  defp fs, do: %{realpath: fn _ -> nil end}

  test "B018: roots inside the checkout become repo-relative write globs, the others data dirs" do
    p = Policy.coerce(policy())
    assert p.write == ["**"]
    assert p.data_write == ["/data/out/**"]
    assert p.repo == @repo and p.home == "/home/u"
  end

  test "B018: the repo-relative checks run: protected paths are refused, a source file needs the tracked check" do
    assert {:block, reason} = Guard.decide(policy(), "write", %{"path" => @repo <> "/.pi/settings.json"}, @repo, fs())
    assert reason =~ "protected"
    assert {:block, _} = Guard.decide(policy(), "write", %{"path" => @repo <> "/node_modules/x/y.js"}, @repo, fs())
    assert {:check_tracked, _} = Guard.decide(policy(), "write", %{"path" => @repo <> "/src/a.ex"}, @repo, fs())
    assert :allow = Guard.decide(policy(), "write", %{"path" => "/data/out/f.csv"}, @repo, fs())
    assert {:block, _} = Guard.decide(policy(), "write", %{"path" => "/etc/passwd"}, @repo, fs())
  end

  test "without a repo every root stays a data dir (the earlier shape)" do
    p = Policy.coerce(%{writes: ["/data/out"]})
    assert p.write == [] and p.data_write == ["/data/out/**"]
  end
end
