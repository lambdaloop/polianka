defmodule Polianka.Records.SwitchTest do
  use ExUnit.Case, async: true

  alias Polianka.Records.Switch

  test "owner and record ids" do
    assert Switch.owner("t1") == "node:t1"
    assert Switch.id("watch", "t1") == "watch:t1"
    assert Switch.kind() == "switch"
  end

  test "hello capabilities: records/1 plus one per kind" do
    caps = Switch.caps()
    assert "records/1" in caps
    assert "records/1:watch" in caps
    assert length(caps) == length(Polianka.Records.Kinds.names()) + 1

    assert Switch.topic_ready?(caps)
    refute Switch.topic_ready?(nil)
    refute Switch.topic_ready?(["jcode/1"])
    assert Switch.topic_ready?(caps, "watch")
    refute Switch.topic_ready?(["records/1"], "watch")
    refute Switch.topic_ready?(["records/1:watch"], "watch")
  end
end
