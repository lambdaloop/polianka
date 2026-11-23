defmodule PoliankaWeb.ReportDevTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias PoliankaWeb.ReportLive.{Components, Git, Model}

  @log "\x1eaaaaaaa1111111111111111111111111111111\x1f2026-11-23T20:00:00Z\x1fAdd the claims list\n" <>
         "10\t2\tlib/a.ex\n3\t0\ttest/a_test.exs\n\n" <>
         "\x1ebbbbbbb2222222222222222222222222222222\x1f2026-11-23T19:00:00Z\x1fFix a typo\n1\t1\tREADME.md\n"

  test "parse_log reads sha, time, message, +/− and files" do
    [a, b] = Git.parse_log(@log)
    assert a["sha"] =~ "aaaaaaa1" and a["msg"] == "Add the claims list"
    assert {a["ins"], a["del"], a["files"]} == {13, 2, 2}
    assert a["paths"] == ["lib/a.ex", "test/a_test.exs"]
    assert {b["ins"], b["del"], b["files"]} == {1, 1, 1}
  end

  test "repo_of and show fail soft" do
    assert Git.repo_of(%{"path" => "/nonexistent/x/dev/worktrees/w"}) == nil
    assert Git.repo_of(%{}) == nil
    assert Git.show("/tmp", "not a sha; rm -rf") == :error
    assert Git.commits([%{"path" => "/nonexistent/dev/worktrees/w", "base_commit" => "a", "last_commit_sha" => "b"}]) == []
  end

  test "commits come from this repo's git log" do
    {head, 0} = System.cmd("git", ["rev-parse", "HEAD"])
    {base, 0} = System.cmd("git", ["rev-parse", "HEAD~2"])
    repo = File.cwd!() |> String.split("/dev/worktrees/") |> hd()
    w = %{"path" => repo <> "/dev/worktrees/x", "base_commit" => String.trim(base), "last_commit_sha" => String.trim(head)}
    cs = Git.commits([w])
    assert Enum.any?(cs, &(&1["sha"] == String.trim(head)))
    assert {:ok, %{text: t}} = Git.show(repo, String.trim(head))
    assert t =~ String.trim(head)
  end

  test "led_to finds claims naming the sha" do
    rs = [%{"claim" => "Claims render", "provenance" => %{"commit" => "aaaaaaa1"}}, %{"claim" => "other"}]
    assert Model.led_to(%{"sha" => "aaaaaaa1111"}, rs) == ["Claims render"]
  end

  test "dev renders folded commit rows with stats and led-to; diff popup colours lines" do
    cs = for c <- Git.parse_log(@log), do: Map.put(c, "led", ["Claims render"])
    html = render_component(&Components.dev/1, commits: cs)
    assert html =~ ~s(id="rp-commits") and not (html =~ ~s(id="rp-commits" open))
    assert html =~ "Commits · 2"
    assert html =~ "+13 −2 · 2 files"
    assert html =~ "led to Claims render"
    assert html =~ ~s(phx-click="diff")

    d = render_component(&Components.diff_dlg/1, diff: %{sha: "aaaaaaa111", msg: "m", text: "+add\n-del\n@@ x", cut: 0})
    assert d =~ ~s(class="da") and d =~ ~s(class="dd") and d =~ ~s(class="dn")
  end
end
