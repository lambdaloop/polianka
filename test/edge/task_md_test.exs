defmodule Polianka.Edge.TaskMdTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Prompts

  @tag :tmp_dir
  test "task.md carries the full card, When finished, the worktree and is read once", %{tmp_dir: d} do
    repo = Path.join(d, "repo")
    cwd = Path.join(repo, "dev/worktrees/s_1")

    s = %{
      "id" => "s_1",
      "name" => "kid",
      "role" => "builder",
      "mode" => "build",
      "topic" => "t1",
      "spawn" => %{"task" => "fix it", "done_when" => ["tests pass"], "access" => %{"write" => ["lib/**"]}}
    }

    assert :ok = Runtime.write_task_md(s, cwd, nil, repo)
    md = File.read!(Path.join(cwd, "dev/sessions/kid/task.md"))
    assert md =~ "# Task card — kid"
    assert md =~ "## Task\nfix it"
    assert md =~ "## Done when\n- tests pass"
    assert md =~ "## Access"
    assert md =~ "## When finished\nMake sure your report has its result line (report_update), then call contact_parent"
    assert md =~ "branch `polianka/wt/t1/s_1`"
    File.write!(Path.join(cwd, "dev/sessions/kid/task.md"), "edited")
    assert :ok = Runtime.write_task_md(s, cwd, nil, repo)
    assert File.read!(Path.join(cwd, "dev/sessions/kid/task.md")) == "edited"
  end

  test "a reviewer's card names do_not_trust" do
    assert Prompts.task_md("r", %{"task" => "review x"}, role: "reviewer") =~ "## do_not_trust\n"
    refute Prompts.task_md("r", %{"task" => "x"}, role: "thread") =~ "do_not_trust"
  end

  defp stab_of(rows) do
    tab = :ets.new(:stab_of, [:public, :set])
    Enum.each(rows, &:ets.insert(tab, &1))
    %{stab: tab}
  end

  test "root_children passes scratch_dir and access" do
    st =
      stab_of(%{
        "s_1" => %{"id" => "s_1", "topic" => "t", "name" => "kid", "role" => "thread", "access" => %{"write" => false}}
      })

    assert [%{"scratch_dir" => "dev/sessions/kid", "access" => %{"write" => false}}] = Runtime.root_children(st, "t")
  end

  test "R13: the presence section is one fixed ask-timeout line; presence and autonomy change nothing" do
    alias Polianka.Root.PromptsRt
    st = %{"now" => 1_000_000, "root_sid" => "r", "children" => [], "autonomy" => %{"s_1" => "ask"}}
    t = PromptsRt.presence_section(st, "s_1")
    assert t =~ "waits until its deadline"
    refute t =~ "AWAY"
    refute t =~ "Autonomy"
    assert PromptsRt.presence_section(Map.put(st, "presence_ping_at", 990_000), "s_1") == t
  end

  test "the manager's per-turn sections: card with obligations and presence, tagged" do
    alias Polianka.Root.PromptsRt

    st = %{
      "now" => 1_000_000,
      "root_sid" => "r",
      "children" => [],
      "topic" => %{"name" => "t"},
      "ledger_lines" => [],
      "obligation_lines" => ["kid waits on Lili: ask A1"],
      "presence_ping_at" => 990_000
    }

    d = PromptsRt.dynamic_for(st, "r")
    assert d =~ ~r/^<polianka_ledger_card>\n/
    assert d =~ "kid waits on Lili: ask A1"
    assert d =~ "<polianka_presence>\nEvery ask waits until its deadline"
    assert PromptsRt.dynamic_for(Map.delete(st, "presence_ping_at"), "r") == d
    # a non-manager message passes through untouched
    r = %{"type" => "prompt", "message" => "hi"}

    assert Runtime.with_prompt_refresh(
             Map.put(stab_of(%{"s_1" => %{"id" => "s_1", "role" => "thread"}}), :roots, %{}),
             "s_1",
             r
           ) == r
  end

  @tag :tmp_dir
  test "task.md gets the task-relevant ledger slice (TS ledger.slice)", %{tmp_dir: d} do
    alias Polianka.Root.PromptsRt

    lines = [
      %{"kind" => "entry", "id" => "L1", "type" => "dead_end", "text" => "parser rewrite in rust failed", "tags" => []},
      %{"kind" => "entry", "id" => "L2", "type" => "fact", "text" => "the parser lives in lib/parse", "tags" => []},
      %{"kind" => "entry", "id" => "L3", "type" => "fact", "text" => "unrelated cooking notes", "tags" => []},
      %{"kind" => "entry", "id" => "L4", "type" => "question", "text" => "which tokenizer?", "fields" => %{}},
      %{"kind" => "entry", "id" => "L5", "type" => "fact", "text" => "pinned parser rule", "pinned" => true}
    ]

    st = %{"root_sid" => "r", "children" => [%{"id" => "s_1", "parent" => "r"}], "ledger_lines" => lines}
    sl = PromptsRt.slice_for(st, "s_1", "speed up the parser")
    assert sl =~ "Relevant notes:\n"
    assert sl =~ "- dead_end parser rewrite in rust failed [L1]"
    assert sl =~ "- fact the parser lives in lib/parse [L2]"
    assert sl =~ "- question which tokenizer? [L4]"
    refute sl =~ "L3"
    refute sl =~ "L5"
    assert PromptsRt.slice_for(%{st | "ledger_lines" => []}, "s_1", "x") == ""

    s = %{"id" => "s_1", "name" => "kid", "role" => "builder", "spawn" => %{"task" => "speed up the parser"}}
    assert :ok = Runtime.write_task_md(s, d, sl)

    assert File.read!(Path.join(d, "dev/sessions/kid/task.md")) =~
             "## Relevant ledger entries\nRelevant notes:\n- dead_end"
  end
end
