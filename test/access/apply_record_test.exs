defmodule Polianka.Access.ApplyRecordTest do
  use ExUnit.Case, async: true
  alias Polianka.Access
  alias Polianka.Access.{Apply, Judge, Parity}
  alias Polianka.Broker.Grants
  alias Polianka.Guard.Policy, as: GPolicy

  @s %{"id" => "s1", "status" => "running", "access" => %{"write" => ["a/**"], "network" => "off"}}

  test "change on a live session relaunches when idle and publishes one event payload" do
    ch = Apply.change(@s, %{"write" => ["a/**", "b/**"], "network" => "off"}, actor: "human", via: "card")
    assert ch.action == {:relaunch_when_idle, "s1"}
    assert ch.fields["access_pending_restart"] == true
    assert ch.added == ["b/**"]
    assert ch.event["applies"] == "next_turn"
    assert ch.event["from"] == @s["access"]
    assert ch.widened
  end

  test "change on a stopped session applies at the next start" do
    ch = Apply.change(%{@s | "status" => "stopped"}, %{"write" => ["a/**"]})
    assert ch.action == :next_start
    assert ch.fields["access_added"] == []
    refute ch.widened
  end

  test "Judge.running prefers the running record over the declared words" do
    run = Access.from_declared(%{"write" => ["/w/x"]}, "/w", "/w")
    row = %{"id" => "s1", "cwd" => "/w", "access" => %{"write" => []}, "effective_access" => run}
    assert Judge.running(row)["rw"] == ["/w/x"]
    assert Judge.running(Map.delete(row, "effective_access"), %{"write" => ["/w/y"]})["rw"] == ["/w/y"]
  end

  test "Guard.Policy.from_record write list is the record's full write list" do
    rec = Access.from_declared(%{"write" => ["/w/x"], "data_write" => ["/d"], "commit" => true, "network" => "off"}, "/w", "/w")
    p = GPolicy.from_record(rec, %{repo: "/w"})
    assert p.write == Access.writable(rec)
    assert p.commit and p.network == "off"
  end

  test "Parity reports a difference and stays quiet on equal lists" do
    assert Parity.report(:access, :k, ["a", "b"], ["b", "a"]) == :same
    ExUnit.CaptureLog.capture_log(fn -> assert {:diff, ["a"], ["b"]} = Parity.report(:access, :k, ["a"], ["b"]) end)
  end

  test "Grants.rebuild writes the cache from core rows, revoked stay revoked" do
    path = Path.join(System.tmp_dir!(), "bg_#{System.unique_integer([:positive])}.json")
    rows = [%{"id" => "g1", "state" => "open", "scope" => %{"topic" => "t"}}, %{"id" => "g2", "state" => "revoked", "scope" => %{}}]
    g = Grants.rebuild(rows, path)
    assert g["g1"]["state"] == "open" and g["g2"]["state"] == "revoked"
    assert Grants.load(path) == g
    File.rm(path)
  end

  test "sandbox write list with :access_record on matches the declared list and reports parity" do
    topic = "t_rec_#{System.unique_integer([:positive])}"
    run = Path.join(System.tmp_dir!(), "run_#{topic}")
    File.mkdir_p!(run)
    Polianka.Flags.set(:access_record, topic, true)
    inp = Polianka.Sandbox.Session.input(id: "s", access: %{"write" => ["/tmp/zz_rec/**"]}, cwd: "/tmp", repo: "/tmp", run: run, role: "root", worktree_topic: topic, landlock: false)
    assert "/tmp/zz_rec/**" in inp.access["write"] or "/tmp/zz_rec" in inp.access["write"]
    File.rm_rf(run)
  end
end
