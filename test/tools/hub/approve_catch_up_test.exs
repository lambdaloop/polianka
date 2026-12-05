defmodule Polianka.Tools.Hub.ApproveCatchUpTest do
  # A card another writer committed to the store, with no pubsub announcement, is still found by hub_approve:
  # the lookup catches the topic up once before it answers "unknown ask".
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @t "tp_approve_catch_up"
  @root "s_root_approve_catch_up"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    ToolHost.topic(@t, @root)
    :ok
  end

  test "hub_approve finds a card appended to the store without a pubsub announcement", %{} do
    id = "ask-approve-#{System.unique_integer([:positive])}"
    created = "2026-12-05T10:00:00Z"

    ask = %{
      "id" => id,
      "node" => "n1",
      "type" => "ask.created",
      "class" => "behavior",
      "origin" => "hub",
      "ts" => created,
      "payload" => %{
        "id" => id,
        "node" => "n1",
        "session" => "s1",
        "route" => "manager",
        "takeaway" => "ship the build",
        "created_at" => created
      }
    }

    {:ok, _} = EventStore.append(ToolHost.store(), @t, [ask])

    r = ToolHost.call(@t, 1, "hub_approve", %{"ask" => id, "option" => "yes"}, @root)
    refute inspect(r) =~ "unknown ask", inspect(r)
  end
end
