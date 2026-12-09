defmodule Polianka.Asks.PromptManagerFirstTest do
  # Lili 2026-12-09: questions only at the start; mid-work choices are recorded with hub_choice
  use ExUnit.Case, async: true

  test "the asks prompt asks Lili only at the start and records mid-work choices" do
    md = File.read!("priv/prompts/asks.md")
    [_, body | _] = String.split(md, "# Asking Lili\n", parts: 2) ++ [""]
    [first, second | _] = String.split(body, "\n")
    assert first =~ "only at the start"
    assert first =~ "questions:"
    assert second =~ "never ask"
    assert second =~ "hub_choice"
  end
end
