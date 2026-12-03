defmodule Polianka.Access.CasesTest do
  @moduledoc """
  The 24 h case table of the access redesign (jcode/dev/sessions/access-redesign/notes.md), replayed
  against the new rules. Each test says which case numbers it covers and whether the card is gone.
  """
  use ExUnit.Case, async: true
  alias Polianka.{Access, Broker}
  alias Polianka.Access.{Bounds, Judge}
  alias Polianka.Broker.Glue

  @moduletag :tmp_dir

  # the judge resolves symlinks and tmp/ is a link to local disk (test_helper.exs): use the real path
  setup %{tmp_dir: d}, do: {:ok, tmp_dir: Polianka.TestPaths.real(d)}

  defp launch(d, declared \\ %{}, mode \\ "build") do
    pe = Path.join(d, "pe")
    pi = Path.join(d, "pi")
    topic = Path.join(d, "topic")
    File.mkdir_p!(pe)
    File.mkdir_p!(pi)
    File.mkdir_p!(topic)
    acc = Bounds.launch_access(declared, mode, "builder", %{roots: [pe, pi], job_hosts: []}, topic, pe)
    {Access.from_declared(Map.put(acc, "network", "hub-only"), pe, pe), pe, pi, topic}
  end

  test "cases 1, 2, 4, 11, 21: new paths in the topic's repos need no request", %{tmp_dir: d} do
    {rec, pe, pi, topic} = launch(d)

    add = %{
      "write" => [
        Path.join(pe, "dev/worktrees/db-fixes"),
        Path.join(pi, "dev/worktrees/watch-v2"),
        Path.join(pi, "crates/new_crate"),
        Path.join(topic, "build/tasks.json")
      ],
      "commit" => true
    }

    assert Judge.covered?(Judge.missing(rec, add, pe))
  end

  test "cases 13, 16: relative entries resolve against the session cwd", %{tmp_dir: d} do
    {rec, pe, _pi, _t} = launch(d)
    m = Judge.missing(rec, %{"write" => ["crates/**", "dev/specs/**"]}, pe)
    assert Judge.covered?(m)
  end

  test "case 18: a symlinked spelling of a granted folder is covered, a config file outside the bounds still reaches Lili",
       %{tmp_dir: d} do
    {rec, pe, _pi, _t} = launch(d)
    File.ln_s!(pe, Path.join(d, "alias"))
    assert Judge.covered?(Judge.missing(rec, %{"write" => [Path.join(d, "alias/src")]}, pe))
    m = Judge.missing(rec, %{"write" => [Path.join(d, "home/.config/tool/config.toml")]}, pe)
    refute Judge.covered?(m)
  end

  test "cases 5, 14: an old expired grant is still honoured, a topic grant has no expiry" do
    now = System.system_time(:millisecond)

    old = %{
      "class" => "jobs",
      "pattern" => "login2: bsub bjobs",
      "state" => "open",
      "topic" => "t1",
      "expires_at" => now - 3_600_000
    }

    assert [%{class: "jobs", pattern: "login2: bsub bjobs"}] = Glue.broker_grants([old], "s1", "t1", now)
    # a grant for another topic does not leak
    assert [] = Glue.broker_grants([old], "s1", "t2", now)
  end

  test "cases 6, 7, 8, 9: a jobs grant on host + programs runs the LSF commands with no card" do
    grants = [%{class: "jobs", pattern: "login2: bsub bjobs bkill bpeek"}]
    req = fn argv -> %{"class" => "jobs", "argv" => argv} end

    for cmd <- ["bsub -n 4 job.sh", "bjobs -w", "bkill 123", "bpeek 123"] do
      assert Broker.granted?(grants, req.(["ssh", "login2", cmd])), cmd
    end

    # an unlisted program or another host still asks
    refute Broker.granted?(grants, req.(["ssh", "login2", "rm -rf /"]))
    refute Broker.granted?(grants, req.(["ssh", "login9", "bsub x"]))
    # `*` runs anything
    assert Broker.granted?([%{class: "jobs", pattern: "*"}], req.(["ssh", "login9", "bsub x"]))
  end

  test "cases 6, 9: a jobs host in the session's access becomes an allowlisted route, no flag" do
    rec = Access.from_declared(%{"write" => [], "job_hosts" => ["login2"]}, "/r", "/r")
    assert rec["jobs"] == true
    assert [p] = Access.job_patterns(rec)
    assert p =~ ~r/^login2: bsub bjobs/
  end

  test "still reach Lili: topic bounds, a path outside the bounds, a program outside the route", %{tmp_dir: d} do
    {rec, pe, _pi, _t} = launch(d)
    # the first Start card proposes the bounds
    assert Bounds.proposed(Path.join(d, "topic"), %{"write" => [pe <> "/**"]}) |> Enum.any?()
    # a write outside every root is still missing
    m = Judge.missing(rec, %{"write" => ["/etc/hosts"]}, pe)
    refute Judge.covered?(m)
    # network widening is still a request
    m = Judge.missing(rec, %{"network" => "on"}, pe)
    refute Judge.covered?(m)
  end

  test "research and audit sessions launch with the topic roots like every child", %{tmp_dir: d} do
    {_, pe, _pi, _t} = launch(d)

    for mode <- ["research", "audit"] do
      acc = Bounds.launch_access(%{"write" => false}, mode, "researcher", %{roots: [pe]}, nil, pe)
      assert Path.join(pe, "**") in acc["write"]
    end
  end

  test "case 3: asking for access the session already has is a no-op, no card", %{tmp_dir: d} do
    {rec, pe, _pi, _t} = launch(d)
    m = Judge.missing(rec, %{"write" => [Path.join(pe, "lib/x.ex")]}, pe)
    assert Judge.covered?(m)
    assert Judge.covered?(Judge.missing(rec, %{}, pe))
  end

  test "case 24: deleting data in the session's own dir stays a data_delete card, never sandbox access", %{tmp_dir: d} do
    {rec, pe, _pi, _t} = launch(d)
    own = Path.join(pe, "dev/sessions/s1/scratch")
    req = %{"class" => "data_delete", "argv" => ["rm", "-rf", own], "paths" => [own]}
    # no standing grant: it asks
    refute Broker.granted?([], req)
    # a grant on another folder does not cover it
    refute Broker.granted?([%{class: "data_delete", pattern: Path.join(d, "other")}], req)
    # writing there is covered by the record, yet the delete is not part of it
    assert Judge.covered?(Judge.missing(rec, %{"write" => [own]}, pe))
  end
end
