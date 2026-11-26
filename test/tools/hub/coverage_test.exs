defmodule Polianka.Tools.Hub.CoverageTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub.Coverage

  @root "/p/topic"

  test "a sibling repo path outside the planned writes is listed once" do
    task = "Fix the guard in /p/sibling/src/a.ts and /p/sibling/src/a.ts, then run tests in src/"

    assert Coverage.uncovered(task, %{"write" => ["src/**"], "network" => "off"}, @root, "/h") == [
             "writes /p/sibling/src/a.ts"
           ]
  end

  test "covered: in the topic folder, under a planned absolute write, /tmp, or a ~ path under a write" do
    task = "edit /p/topic/lib/x.ex, write /data/out/run1/a.csv, scratch in /tmp/w and ~/cache/z"
    acc = %{"write" => ["/data/out/**", "/h/cache"]}
    assert Coverage.uncovered(task, acc, @root, "/h") == []
  end

  test "~ expands to home" do
    assert Coverage.uncovered("update ~/other/repo/a.txt", %{}, @root, "/h") == ["writes /h/other/repo/a.txt"]
  end

  test "paths a task only reads or forbids are not writes; negated network/commit are not asked" do
    task = """
    Re-check the checklist in /p/elixir/docs/parity-checklist.md against main and read the reports in /p/jcode/dev/sessions/a and /p/jcode/dev/sessions/b.
    Never open /nvme1/data/core.db, not even read-only. Do not commit; no network needed.
    Write your findings to your session folder.
    """

    assert Coverage.uncovered(task, %{"write" => [], "network" => "off"}, @root, "/h") == []
  end

  test "network and commits without access" do
    assert Coverage.uncovered("pip install foo then commit", %{"network" => "off"}, @root, "/h") ==
             ["network: on (planned: off)", "commits"]

    assert Coverage.uncovered("pip install foo then commit", %{"network" => "on", "commit" => true}, @root, "/h") == []
  end

  test "warning text" do
    assert Coverage.warning([]) == nil
    assert Coverage.warning(["commits"]) =~ "Not covered by the planned access: commits."
  end
end
