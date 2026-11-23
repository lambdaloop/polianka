defmodule Polianka.Edge.TaskMdTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Prompts

  @tag :tmp_dir
  test "task.md carries the full card, When finished, the worktree and is read once", %{tmp_dir: d} do
    cwd = Path.join(d, "worktrees/s_1")
    s = %{"id" => "s_1", "name" => "kid", "role" => "builder",
          "spawn" => %{"task" => "fix it", "done_when" => ["tests pass"], "access" => %{"write" => ["lib/**"]}}}
    assert :ok = Runtime.write_task_md(s, cwd)
    md = File.read!(Path.join(cwd, "dev/sessions/kid/task.md"))
    assert md =~ "# Task card — kid"
    assert md =~ "## Task\nfix it"
    assert md =~ "## Done when\n- tests pass"
    assert md =~ "## Access"
    assert md =~ "## When finished\nMake sure your report has its result line (report_update), then call contact_parent"
    assert md =~ "branch `pe/s_1`"
    File.write!(Path.join(cwd, "dev/sessions/kid/task.md"), "edited")
    assert :ok = Runtime.write_task_md(s, cwd)
    assert File.read!(Path.join(cwd, "dev/sessions/kid/task.md")) == "edited"
  end

  test "a reviewer's card names do_not_trust" do
    assert Prompts.task_md("r", %{"task" => "review x"}, role: "reviewer") =~ "## do_not_trust\n"
    refute Prompts.task_md("r", %{"task" => "x"}, role: "thread") =~ "do_not_trust"
  end

  test "root_children passes scratch_dir and access" do
    st = %{sessions: %{"s_1" => %{"id" => "s_1", "topic" => "t", "name" => "kid", "role" => "thread", "access" => %{"write" => false}}}}
    assert [%{"scratch_dir" => "dev/sessions/kid", "access" => %{"write" => false}}] = Runtime.root_children(st, "t")
  end

  test "presence comes from a recent web ping, autonomy from the session's level" do
    alias Polianka.Root.PromptsRt
    st = %{"now" => 1_000_000, "root_sid" => "r", "children" => [], "autonomy" => %{"s_1" => "ask"}}
    assert PromptsRt.presence_section(st, "s_1") =~ "Lili is AWAY"
    assert PromptsRt.presence_section(st, "s_1") =~ "Autonomy ASK."
    assert PromptsRt.presence_section(Map.put(st, "presence_ping_at", 990_000), "s_1") =~ "Lili is PRESENT"
    assert PromptsRt.presence_section(Map.put(st, "presence_ping_at", 1), "s_1") =~ "Lili is AWAY"
  end
end
