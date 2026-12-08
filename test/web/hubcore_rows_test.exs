defmodule PoliankaWeb.HubcoreRowsTest do
  @moduledoc "Row 68 (session delete) against the real core."
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Actions, Fixtures}
  alias Polianka.Topic

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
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
end
