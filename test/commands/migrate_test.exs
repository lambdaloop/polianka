defmodule Polianka.Commands.MigrateTest do
  use ExUnit.Case, async: true
  alias Polianka.Commands.Migrate

  test "unfinished rows become command.created, finished rows are skipped" do
    rows = [
      {"hub_command", "a", "t", %{"status" => "sent", "op" => "rpc", "node" => "n", "actor" => "u", "via" => "web"}},
      {"hub_command", "b", "t", %{"status" => "ok", "op" => "rpc"}},
      {"edge_cmd", "c", nil, %{"status" => "pending", "edge" => "ws1", "cmd" => %{"op" => "spawn"}}}
    ]

    assert %{events: [e1, e2], skipped: 1} = Migrate.plan(rows)
    assert e1["id"] == "mig-a" and e1["payload"]["op"] == "rpc"
    assert e2["topic"] == "_cmd:ws1" and e2["payload"]["cmd"]["op"] == "spawn"
  end
end
