defmodule Polianka.Access.ApplyRecordTest do
  use ExUnit.Case, async: true
  alias Polianka.Access
  alias Polianka.Access.{Apply, Judge}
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
    rec =
      Access.from_declared(
        %{"write" => ["/w/x"], "data_write" => ["/d"], "commit" => true, "network" => "off"},
        "/w",
        "/w"
      )

    p = GPolicy.from_record(rec, %{repo: "/w"})
    assert p.write == Access.writable(rec)
    assert p.commit and p.network == "off"
  end

  test "Grants.rebuild writes the cache from core rows, revoked stay revoked" do
    path = Path.join(System.tmp_dir!(), "bg_#{System.unique_integer([:positive])}.json")

    rows = [
      %{"id" => "g1", "state" => "open", "scope" => %{"topic" => "t"}},
      %{"id" => "g2", "state" => "revoked", "scope" => %{}}
    ]

    g = Grants.rebuild(rows, path)
    assert g["g1"]["state"] == "open" and g["g2"]["state"] == "revoked"
    assert Grants.load(path) == g
    File.rm(path)
  end

  test "Grants.restore rebuilds a lost cache, keeps edge-only grants, never reopens a local revoke" do
    path = Path.join(System.tmp_dir!(), "bg_#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    rows = [%{"id" => "g1", "state" => "open"}, %{"id" => "g2", "state" => "open"}]

    assert %{"g1" => %{"state" => "open"}, "g2" => %{"state" => "open"}} = Grants.restore(rows, path)

    # the edge revoked g2 and created g3, neither is in core yet: core's snapshot must not undo them
    Grants.record(path, %{"op" => "revoked", "grant" => "g2"})
    Grants.record(path, %{"op" => "created", "grant" => "g3", "class" => "jobs", "scope" => %{}})
    g = Grants.restore(rows, path)
    assert g["g1"]["state"] == "open" and g["g2"]["state"] == "revoked" and g["g3"]["state"] == "open"
  end

  test "sandbox write list is the record's rw plus own dirs" do
    topic = "t_rec_#{System.unique_integer([:positive])}"
    run = Path.join(System.tmp_dir!(), "run_#{topic}")
    File.mkdir_p!(run)

    inp =
      Polianka.Sandbox.Session.input(
        id: "s",
        access: %{"write" => ["/tmp/zz_rec/**"]},
        cwd: "/tmp",
        repo: "/tmp",
        run: run,
        role: "root",
        worktree_topic: topic,
        landlock: false
      )

    assert Enum.any?(inp.access["write"], &String.starts_with?(&1, "/tmp/zz_rec"))
    File.rm_rf(run)
  end

  test "launch_writes: record list, none for write false, manager/root nothing, cwd otherwise" do
    assert GPolicy.launch_writes(%{"access" => %{"write" => false}}, "/w") == []
    acc = %{"write" => ["/w/x"]}
    assert GPolicy.launch_writes(%{"access" => acc}, "/w") == Access.writable(Access.from_declared(acc, "/w", "/w"))
    assert GPolicy.launch_writes(%{"role" => "manager"}, "/w") == []
    assert GPolicy.launch_writes(%{"role" => "root"}, "/w") == []
    assert GPolicy.launch_writes(%{"role" => "worker"}, "/w") == ["/w"]
  end
end
