defmodule Polianka.Jcode.EffortTest do
  use ExUnit.Case, async: false

  alias Polianka.Jcode.Effort

  setup do
    on_exit(fn -> Application.delete_env(:polianka, :effort_defaults) end)
    :ok
  end

  test "the shipped table plans Opus 5.5 medium, Sonnet 5.5 high and Haiku 5.5 xhigh, never low" do
    assert Effort.planned("anthropic/claude-opus-5-5") == "medium"
    assert Effort.planned("claude/claude-sonnet-5-5") == "high"
    assert Effort.planned("claude/claude-haiku-5-5") == "xhigh"
    assert Effort.planned("openai/gpt-5.5") == "xhigh"
    assert Effort.planned(nil) == "xhigh"
  end

  test "the table can be overridden in application config, unknown levels are ignored" do
    Application.put_env(:polianka, :effort_defaults, %{"haiku-5.5" => "high", "sonnet-5.5" => "bogus"})
    assert Effort.planned("claude/claude-haiku-5-5") == "high"
    assert Effort.planned("claude/claude-sonnet-5-5") == "high"
  end

  test "default/1 is the family level on the wire for an unset effort, never low (bedrock, sidecar, hosted search)" do
    assert Effort.default("bedrock/anthropic.claude-opus-5-5") == Effort.wire("medium")
    assert Effort.default("claude/claude-sonnet-5-5") == Effort.wire("high")
    assert Effort.default("claude/claude-haiku-5-5") == Effort.wire("xhigh")
    assert Effort.default("openai/gpt-5.5") == Effort.wire("xhigh")
    assert Effort.default(nil) == Effort.wire("xhigh")
    refute Enum.any?(["claude/claude-opus-5-5", "claude/claude-sonnet-5-5", "x"], &(Effort.default(&1) == "low"))
  end

  test "family and always-on models" do
    assert Effort.family("anthropic/claude-opus-5-5") == "opus-5.5"
    assert Effort.family("claude-haiku-5.5") == "haiku-5.5"
    assert Effort.family("openai/gpt-5.5") == nil
    assert Effort.always_on?("claude/claude-opus-5-5")
    assert Effort.always_on?("claude/claude-fable-5-1")
    refute Effort.always_on?("claude/claude-sonnet-5-5")
  end

  test "resolve keeps a stored level that is a real level and replaces anything else" do
    assert Effort.resolve("high", "claude/claude-sonnet-5-5") == {"high", nil}
    assert Effort.resolve("low", "claude/claude-sonnet-5-5") == {"low", nil}
    assert Effort.resolve("off", "claude/claude-haiku-5-5") == {"off", nil}
    assert Effort.resolve(nil, "claude/claude-opus-5-5") == {"medium", :missing}
    assert Effort.resolve("", "claude/claude-haiku-5-5") == {"xhigh", :missing}
    assert Effort.resolve("swarm", "claude/claude-sonnet-5-5") == {"high", :invalid}
    assert Effort.resolve("none", "claude/claude-sonnet-5-5") == {"high", :invalid}
    assert Effort.resolve("bogus", "claude/claude-haiku-5-5") == {"xhigh", :invalid}
    assert Effort.resolve("off", "claude/claude-opus-5-5") == {"medium", :off_always_on}
    assert Effort.resolve("off", nil) == {"xhigh", :off_unknown_model}
    assert Effort.resolve("off", "") == {"xhigh", :off_unknown_model}
    assert Effort.resolve("off", "unknown") == {"xhigh", :off_unknown_model}
    assert Effort.resolve("off", "claude/claude-haiku-5-5") == {"off", nil}
  end

  test "wire maps minimal to low and off to none, other levels as they are" do
    assert Effort.wire("minimal") == "low"
    assert Effort.wire("off") == "none"
    assert Effort.wire("low") == "low"
    assert Effort.wire("xhigh") == "xhigh"
  end
end
