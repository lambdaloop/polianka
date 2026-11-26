defmodule Polianka.Access.RecordTest do
  use ExUnit.Case, async: true
  alias Polianka.Access
  alias Polianka.Access.{GitDirs, Policy, Record}

  @decl %{
    "write" => ["src"],
    "data_write" => ["/data/x"],
    "commit" => true,
    "network" => "hub-only",
    "jobs" => true,
    "job_hosts" => ["h1"]
  }

  test "effective/2 gives a record whose map round-trips" do
    r = Policy.effective(@decl, %{root: "/r", cwd: "/r"})

    assert %Record{
             write: ["/r/src"],
             nodelete: ["/data/x"],
             network: "hub-only",
             commit: true,
             jobs: true,
             job_hosts: ["h1"]
           } = r

    assert ^r = %{Record.from_map(Record.to_map(r)) | session: r.session}
    assert Record.to_map(r)["record_v"] == 2
  end

  test "from_map reads an old map without record_v and ignores non-records" do
    old = Access.from_declared(@decl, "/r") |> Map.delete("record_v")
    assert %Record{write: ["/r/src"]} = Record.from_map(old)
    assert Record.from_map(%{"x" => 1}) == nil
  end

  test "a manager or root never writes" do
    for role <- ["manager", "root"] do
      r = Policy.effective(%{"write" => ["**"]}, %{root: "/r", cwd: "/r", role: role})
      assert r.write == []
      refute Policy.covers?(r, "/r/a", :write)
    end
  end

  test "widening and covers? read the record" do
    old = Policy.effective(@decl, %{root: "/r", cwd: "/r"})
    wide = Policy.effective(Map.put(@decl, "write", ["src", "docs"]), %{root: "/r", cwd: "/r"})
    assert Policy.widening(old, wide) == ["writes: /r/docs"]
    assert Policy.widening(old, old) == []
    assert Policy.covers?(old, "/r/src/a.ex", :write)
    refute Policy.covers?(old, "/r/docs/a.md", :write)
  end

  test "git dirs come from one module" do
    assert GitDirs.branch_dirs("/g", "polianka/wt/t") ==
             ["/g/objects", "/g/refs/heads/polianka/wt/t", "/g/logs/refs/heads/polianka/wt/t"]

    assert GitDirs.head_prefix("ref: refs/heads/polianka/wt/abc/main\n") == "polianka/wt/abc"
    assert GitDirs.head_prefix("ref: refs/heads/main\n") == nil
    assert GitDirs.branch_prefix(nil) == "polianka/wt"
  end
end
