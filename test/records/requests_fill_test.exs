defmodule Polianka.Records.RequestsFillTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.EdgeLink.CmdLog
  alias Polianka.EventStore
  alias Polianka.Records.{Requests, Shadow, Switch}
  alias Polianka.Records.Requests.Fill

  @edge "e1"

  setup do
    s = start_store(:event_store)
    Shadow.reset("adhoc", Fill.topic(@edge))
    %{s: s}
  end

  defp cmd(s, id, cmd \\ %{"op" => "write_files"}) do
    c = %{
      "edge" => @edge,
      "id" => id,
      "cmd" => cmd,
      "created_ms" => 1,
      "expires_at" => 9_999_999_999_999,
      "status" => "pending"
    }

    {:ok, _} = CmdLog.create(s, c)
    c
  end

  defp old_result(s, id, status) do
    ev = %{
      "id" => "res-" <> id,
      "type" => "command.result",
      "node" => @edge,
      "payload" => %{"cmd_id" => id, "status" => status, "result" => %{"n" => 1}}
    }

    {:ok, _} = EventStore.append(s, CmdLog.topic(@edge), [ev])
  end

  test "fill makes one request per open command, same id, and is idempotent (c13)", %{s: s} do
    cmd(s, "c1")
    cmd(s, "c2")
    old_result(s, "c2", "applied")

    assert {:ok, %{filled: ["c1"], errors: []}} = Fill.fill(s, s, @edge)
    r = Requests.get(s, "adhoc", "c1")
    assert r.owner == "machine:e1" and r.state == "new" and r.data["cmd"] == %{"op" => "write_files"}
    assert Requests.get(s, "adhoc", "c2") == nil

    assert {:ok, %{filled: ["c1"], errors: []}} = Fill.fill(s, s, @edge)
    assert Requests.get(s, "adhoc", "c1").version == r.version
  end

  test "a repeated edge result is the same row (issue 3)", %{s: s} do
    cmd(s, "c1")
    {:ok, _} = Fill.fill(s, s, @edge)
    assert {:ok, %{state: "done"} = r} = Fill.result(s, @edge, "c1", "applied", %{"n" => 1})
    assert {:ok, :duplicate} = Fill.result(s, @edge, "c1", "applied", %{"n" => 1})
    assert {:ok, :duplicate} = Fill.result(s, @edge, "c1", "failed", %{})
    assert Requests.get(s, "adhoc", "c1").version == r.version
  end

  test "rollback rebuilds the old queue as stored minus delivered", %{s: s} do
    cmd(s, "c1")
    cmd(s, "c2")
    {:ok, _} = Fill.fill(s, s, @edge)
    {:ok, _} = Fill.result(s, @edge, "c1", "applied", %{"n" => 1})

    {:ok, old} = Fill.old_queue(s, s, @edge)
    assert old["c1"]["status"] == "applied" and old["c1"]["result"] == %{"n" => 1}
    assert old["c2"]["status"] == "pending"
  end

  test "shadow logs a diff until filled, then runs clean; flip and rollback", %{s: s} do
    cmd(s, "c1")
    {:ok, old} = CmdLog.load(s, @edge)
    assert Fill.shadow(s, s, @edge) == {:ok, old}

    assert %{differ: 1, last_diffs: [%{diffs: [%{new: "missing", old: "pending"}]} | _]} =
             Shadow.report("adhoc", Fill.topic(@edge))

    {:ok, _} = Fill.fill(s, s, @edge)
    Fill.shadow(s, s, @edge)
    {:ok, _} = Fill.result(s, @edge, "c1", "applied", %{"n" => 1})
    # the new path has the result, the old log does not yet: a diff
    Fill.shadow(s, s, @edge)
    old_result(s, "c1", "applied")
    Fill.shadow(s, s, @edge)
    assert %{same: 2, differ: 2} = Shadow.report("adhoc", Fill.topic(@edge))

    assert Fill.mode(s, @edge) == "old"
    {:ok, _} = Switch.set(s, "hub", "adhoc", Fill.topic(@edge), "new")
    assert Fill.mode(s, @edge) == "new"

    Application.put_env(:polianka, :records_rollback, true)
    on_exit(fn -> Application.delete_env(:polianka, :records_rollback) end)
    assert Fill.mode(s, @edge) == "old"
  end
end
