defmodule Polianka.CLI.OpenEdgelessTest do
  # the core-only hub has no Edge.Runtime: `topic list` and `topic owner` must answer, not exit with noproc
  use ExUnit.Case, async: false
  alias Polianka.CLI.Open

  setup do
    Polianka.Config.put_test(:roles, ["core"])
  end

  test "edgeless? only for a node with core and no edge or topic role" do
    assert Open.edgeless?(["core"])
    refute Open.edgeless?(["core", "edge"])
    refute Open.edgeless?(["topic"])
    refute Open.edgeless?([])
  end

  test "a core-only hub lists no topic and owns none instead of edge busy or down" do
    assert Open.sessions() == []
    assert Open.list_text("/w/proj") == {:print, ""}
    assert {:print, own} = Open.owner("proj", "/w/proj")
    assert own == "none" or String.starts_with?(own, "topic_node\t")
  end
end
