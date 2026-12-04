defmodule Polianka.Events.Sink.LocalNodeTest do
  use ExUnit.Case, async: false
  alias Polianka.Events.Sink.Local

  # the owner rows of a node's sessions were claimed as Daemon.edge_id(): a renamed event node got not_owner
  test "the event node stays the daemon edge id, also on a topic node with an edge name" do
    old = Application.get_env(:polianka, :topic_node)

    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :topic_node, old), else: Application.delete_env(:polianka, :topic_node)
    end)

    Application.put_env(:polianka, :topic_node, edge: "host-a")
    assert Local.event_node() == Polianka.Jcode.Daemon.edge_id()
  end
end
