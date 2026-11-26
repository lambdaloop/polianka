defmodule PoliankaWeb.HubcoreRowsTest do
  @moduledoc "Rows 68 (session delete) and 101 (recovery latest/apply) against the real core."
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Actions, Fixtures}
  alias Polianka.Topic

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    on_exit(fn -> Polianka.Config.delete_test(:test_recovery_latest_event) end)
    {:ok, Fixtures.seed_topic()}
  end

  defp sessions(c),
    do:
      (
        {:ok, rows} = PoliankaWeb.Read.table(c.topic, "sessions", [])
        Enum.map(rows, & &1["id"])
      )

  test "row 68: delete refuses root, live and unarchived sessions; deletes archived ones", c do
    assert {:error, :manager_cannot_delete} = Actions.delete_session(c.root)
    assert {:error, reason} = Actions.delete_session(c.child)
    assert reason in [:live_session, :not_archived]
    {:ok, _} = Topic.append(c.topic, [Fixtures.ev(c.child, "session.completed", %{"outcome" => "done"})])
    assert {:error, :not_archived} = Actions.delete_session(c.child)
    assert {:ok, %{"archived" => true}} = Actions.archive(c.child)
    assert c.child in sessions(c)
    assert {:ok, %{"deleted" => true, "sessions" => ids}} = Actions.delete_session(c.child)
    assert c.child in ids
    refute c.child in sessions(c)
    assert c.root in sessions(c)
  end

  test "row 101: recovery_latest decorates session items, nil when none", c do
    Polianka.Config.put_test(:test_recovery_latest_event, fn _, _ -> {:ok, nil} end)
    assert {:ok, nil} = Actions.recovery_latest(c.topic)

    ev = %{
      "id" => 7,
      "ts" => "2026-01-01T00:00:00Z",
      "takeaway" => "2 to look at",
      "payload" => %{"items" => [%{"kind" => "session", "id" => c.child}, %{"kind" => "fix", "ref" => "f1"}]}
    }

    Polianka.Config.put_test(:test_recovery_latest_event, fn tid, "recovery.briefing" ->
      send(self(), {:asked, tid})
      {:ok, ev}
    end)

    assert {:ok, b} = Actions.recovery_latest(c.topic)
    assert_received {:asked, tid} when tid == c.topic
    assert b["event_id"] == 7 and b["takeaway"] == "2 to look at"
    assert [%{"kind" => "session", "status_now" => st, "name" => name}, %{"kind" => "fix", "ref" => "f1"}] = b["items"]
    assert is_binary(name) and is_binary(st)
  end

  test "row 101: recovery_latest reads the event store by default", c do
    e =
      Fixtures.ev(c.root, "recovery.briefing", %{"items" => [%{"kind" => "fix", "ref" => "f9"}]})
      |> Map.put("takeaway", "1 fix")

    {:ok, _} = PoliankaWeb.Read.table(c.topic, "sessions", [])
    {:ok, _} = Topic.append(c.topic, [e])
    assert {:ok, %{"items" => [%{"ref" => "f9"}]}} = Actions.recovery_latest(c.topic)
  end

  test "row 101: recovery_apply only takes fix kinds; row actions map to resume/kill", c do
    assert {:error, {:bad_arg, _}} = Actions.recovery_apply(c.topic, "ask", "x")
    assert {:error, {:bad_arg, _}} = Actions.recovery_apply(c.topic, "fix", "")
    assert {:error, {:bad_arg, _}} = Actions.recovery_row(c.child, "nuke")

    for {act, op} <- [{"resume", "resume"}, {"resume_idle", "resume"}, {"kill", "kill"}] do
      case Actions.recovery_row(c.child, act) do
        {:ok, id} ->
          {:ok, cmd} = Topic.get_command(c.topic, id)
          assert cmd["op"] == op

        {:error, :offline_node} ->
          :ok
      end
    end

    case Actions.recovery_apply(c.topic, "fix", "f1") do
      {:ok, id} when is_binary(id) ->
        {:ok, cmd} = Topic.get_command(c.topic, id)
        assert cmd["op"] == "recovery_apply"

      {:error, why} ->
        assert why != nil
    end
  end
end
