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

    assert Git.commits([%{"path" => "/nonexistent/dev/worktrees/w", "base_commit" => "a", "last_commit_sha" => "b"}]) ==
             []
  end

  test "commits come from this repo's git log" do
    {head, 0} = System.cmd("git", ["rev-parse", "HEAD"])
    # one commit only: a large commit in range (the jcode snapshot numstat takes ~45 s) exceeds Git's 4 s timeout
    {base, 0} = System.cmd("git", ["rev-parse", "HEAD~1"])
    repo = File.cwd!() |> String.split("/dev/worktrees/") |> hd()

    w = %{
      "path" => repo <> "/dev/worktrees/x",
      "base_commit" => String.trim(base),
      "last_commit_sha" => String.trim(head)
    }

    cs = Git.commits([w])
    assert Enum.any?(cs, &(&1["sha"] == String.trim(head)))
    assert {:ok, %{text: t}} = Git.show(repo, String.trim(head))
    assert t =~ String.trim(head)
  end

  test "led_to finds claims naming the sha" do
    rs = [%{"claim" => "Claims render", "provenance" => %{"commit" => "aaaaaaa1"}}, %{"claim" => "other"}]
    assert Model.led_to(%{"sha" => "aaaaaaa1111"}, rs) == ["Claims render"]
  end

  test "dev renders commit rows (folded) with stats and led-to; diff popup colours lines" do
    cs = for c <- Git.parse_log(@log), do: Map.put(c, "led", ["Claims render"])
    html = render_component(&Components.dev/1, commits: cs)
    # Commits are always folded (R11 / LMWTQ2LG25T)
    refute html =~ ~s(id="rp-commits" open)
    assert html =~ "Commits · 2"
    assert html =~ "+13 −2" and html =~ "2 files"
    assert html =~ "led to Claims render"
    assert html =~ ~s(phx-click="diff")

    d = render_component(&Components.diff_dlg/1, diff: %{sha: "aaaaaaa111", msg: "m", text: "+add\n-del\n@@ x", cut: 0})
    assert d =~ ~s(class="da") and d =~ ~s(class="dd") and d =~ ~s(class="dn")
  end

  test "attach_checks gives each commit the runs since the commit before it" do
    cs = [
      %{"sha" => "b", "at" => "2026-11-23T20:00:00Z"},
      %{"sha" => "a", "at" => "2026-11-23T19:00:00Z"},
      %{"sha" => "x"}
    ]

    ks = [
      %{"at" => "2026-11-23T19:30:00Z", "cmd" => "mix test", "outcome" => "3 passed", "failed" => false},
      %{"at" => "2026-11-23T18:30:00Z", "cmd" => "mix test", "outcome" => "1 failed", "failed" => true},
      %{"at" => "2026-11-23T21:00:00Z", "cmd" => "late", "outcome" => "2 passed", "failed" => false}
    ]

    [b, a, x] = Model.attach_checks(cs, ks)
    assert Enum.map(b["checks"], & &1["outcome"]) == ["3 passed"]
    assert Enum.map(a["checks"], & &1["outcome"]) == ["1 failed"]
    assert x["checks"] == []
  end

  test "dev shows per-commit checks and a folded Checks list, amber when one failed" do
    k1 = %{"at" => "2026-11-23T19:30:00Z", "cmd" => "mix test test/web", "outcome" => "3 passed", "failed" => false}
    k2 = %{"at" => "2026-11-23T18:30:00Z", "cmd" => "mix test", "outcome" => "1 failed", "failed" => true}

    cs = [
      %{"sha" => "bbbbbbb2", "msg" => "B", "at" => "2026-11-23T20:00:00Z", "checks" => [k1]},
      %{"sha" => "aaaaaaa1", "msg" => "A", "checks" => []}
    ]

    html = render_component(&Components.dev/1, commits: cs, checks: [k1, k2])
    assert html =~ "checks 1 passed"
    assert html =~ ~s(id="rp-checks") and html =~ "1/2 commits checked" and html =~ "1 failed"
    assert html =~ "rp-amber" and html =~ "mix test test/web"
    refute render_component(&Components.dev/1, commits: cs, checks: [k1]) =~ "rp-amber"
  end

  test "files touched aggregates numstat across commits, folded" do
    cs =
      Git.parse_log(
        @log <> "\x1eccccccc3333333333333333333333333333333\x1f2026-11-23T21:00:00Z\x1fMore\n5\t5\tlib/a.ex\n"
      )

    [a | _] = ft = Git.files_touched(cs)
    assert a == %{"path" => "lib/a.ex", "ins" => 15, "del" => 7, "n" => 2}
    assert length(ft) == 3
    html = render_component(&Components.dev/1, commits: cs)
    assert html =~ ~s(id="rp-files") and html =~ "Files touched · 3" and html =~ "+15 −7 · 2 commits"
    refute html =~ ~s(id="rp-files" open)
  end
end
