defmodule Polianka.Events.Sink.LocalNodeTest do
  use ExUnit.Case, async: false
  alias Polianka.Events.Sink.Local

  test "on a topic node the events carry the host, not nonode@nohost" do
    old = Application.get_env(:polianka, :topic_node)

    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :topic_node, old), else: Application.delete_env(:polianka, :topic_node)
    end)

    Application.put_env(:polianka, :topic_node, edge: "host-a")
    assert Local.event_node() == "host-a"
    Application.delete_env(:polianka, :topic_node)
    assert Local.event_node() == Polianka.Jcode.Daemon.edge_id()
  end
end
