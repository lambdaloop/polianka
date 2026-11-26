defmodule Polianka.Projection.ConfigSetTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(p),
    do: %{
      "id" => "e-#{:erlang.unique_integer([:positive])}",
      "topic" => "t",
      "seq" => 1,
      "type" => "config.set",
      "class" => "control",
      "origin" => "core",
      "ts" => "2026-11-25T00:00:00Z",
      "payload" => p
    }

  test "a topic-scoped key is held in the projection, a nil value clears it" do
    st = Projection.apply(Projection.new(), ev(%{"key" => "tool_deadline_ms", "value" => 5_000}))
    assert Projection.config(st) == %{tool_deadline_ms: 5_000}
    st = Projection.apply(st, ev(%{"key" => "tool_deadline_ms", "value" => nil}))
    assert Projection.config(st) == %{}
  end

  test "user-only, unknown and out-of-bounds entries are ignored" do
    st = Projection.new()

    for p <- [
          %{"key" => "ack_clear_ms", "value" => 1},
          %{"key" => "nope_key", "value" => 1},
          %{"key" => "tool_deadline_ms", "value" => -3}
        ] do
      assert Projection.config(Projection.apply(st, ev(p))) == %{}
    end
  end

  test "a fresh projection holds no overrides" do
    assert Projection.config(Projection.new()) == %{}
  end
end
