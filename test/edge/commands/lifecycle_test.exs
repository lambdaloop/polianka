defmodule Polianka.Edge.Commands.LifecycleTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Commands.Lifecycle

  @live ["working", "idle"]
  @sessions %{
    "m" => %{"id" => "m", "topic" => "t", "role" => "manager", "status" => "idle"},
    "w" => %{"id" => "w", "topic" => "t", "role" => "worker", "status" => "working"},
    "d" => %{"id" => "d", "topic" => "t", "role" => "worker", "status" => "failed"},
    "o" => %{"id" => "o", "topic" => "u", "role" => "worker", "status" => "idle"}
  }

  test "topic falls back from the command to args to the session" do
    assert Lifecycle.topic(%{"topic" => "a"}, @sessions, "w") == "a"
    assert Lifecycle.topic(%{"args" => %{"topic" => "b"}}, @sessions, "w") == "b"
    assert Lifecycle.topic(%{}, @sessions, "w") == "t"
    assert Lifecycle.topic(%{}, @sessions, nil) == nil
  end

  test "live ids and the pause_all set" do
    assert Lifecycle.live_ids(@sessions, "t", @live) == ["m", "w"]
    assert Lifecycle.pause_all_set(@sessions, "t", @live) == ["w"]
  end

  test "pause_check" do
    assert {:error, "pause: unknown session \"x\""} = Lifecycle.pause_check(nil, "x", @live)
    assert :dup = Lifecycle.pause_check(%{"status" => "paused"}, "x", @live)
    assert {:error, "pause: session d is failed"} = Lifecycle.pause_check(@sessions["d"], "d", @live)
    assert :ok = Lifecycle.pause_check(@sessions["w"], "w", @live)
  end

  test "flag and control_applied" do
    assert Lifecycle.flag?(%{"now" => true}, "now")
    assert Lifecycle.flag?(%{"args" => %{"resume" => true}}, "resume")
    refute Lifecycle.flag?(%{"now" => "yes"}, "now")

    assert %{"cmd" => "c", "op" => "pause", "node" => "w", "affected" => ["w"], "initiator" => "lili"} =
             Lifecycle.control_applied(%{"cmd_id" => "c", "actor" => "lili"}, "pause", "w", ["w"])
  end
end
