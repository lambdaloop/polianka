defmodule Polianka.Session.ModelSpecTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server

  test "model_info provider display names map to the picker's provider keys" do
    assert Server.model_spec("Claude", "claude-sonnet-5-5") == "anthropic/claude-sonnet-5-5"
    assert Server.model_spec("OpenAI", "gpt-6.1") == "openai/gpt-6.1"
    assert Server.model_spec("DeepSeek", "deepseek-flash") == "deepseek/deepseek-flash"
    assert Server.model_spec("Fake", "fake") == "fake/fake"
    assert Server.model_spec(nil, "m") == "m"
    assert Server.model_spec("Claude", "anthropic/claude-opus-5-5") == "anthropic/claude-opus-5-5"
  end
end
