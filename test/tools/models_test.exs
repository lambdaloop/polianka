defmodule Polianka.Tools.ModelsTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Models

  @rows [
    %{"provider" => "anthropic", "id" => "claude-sonnet-5-5"},
    %{"provider" => "anthropic", "id" => "claude-sonnet-4-6"},
    %{"provider" => "anthropic", "id" => "claude-opus-5-5"},
    %{"provider" => "openai", "id" => "gpt-5.5"}
  ]

  test "an unknown model names the value, lists close matches and every valid model" do
    msg = Models.unknown_model("claude-sonet-5-5", @rows)
    assert msg =~ ~s(unknown model "claude-sonet-5-5"; did you mean "claude-sonnet-5-5")
    assert msg =~ "valid: "
    assert msg =~ "claude-opus-5-5"
  end

  test "an unknown model with no close match gets no hint" do
    msg = Models.unknown_model("gemini", @rows)
    assert msg =~ ~s(unknown model "gemini"; valid: )
    refute msg =~ "did you mean"
  end

  test "an unknown thinking level names the value and the valid levels" do
    assert Models.unknown_thinking("turbo") ==
             ~s(unknown thinking level "turbo"; valid: off, minimal, low, medium, high, xhigh)
  end

  test "a short name resolves to the newest matching model, with its thinking suffix" do
    assert {:ok, %{"id" => "claude-sonnet-5-5"}, nil} = Models.resolve("sonnet", @rows)
    assert {:ok, %{"id" => "claude-opus-5-5"}, "high"} = Models.resolve("opus:high", @rows)
  end

  test "a name no model matches is an error, never a guess" do
    assert {:error, ~s(no available model matches "nonesuch")} = Models.resolve("nonesuch", @rows)
  end
end
