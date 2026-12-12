defmodule Polianka.Asks.PromptManagerFirstTest do
  # Lili 2026-12-09: one question set at the start; mid-work choices are recorded with hub_choice.
  # Lili 2026-12-11: a question only she can answer may come any time, as a non-blocking card, never in prose.
  use ExUnit.Case, async: true

  test "the asks prompt: a question set at the start, mid-work questions non-blocking, choices recorded" do
    md = File.read!("priv/prompts/asks.md")
    [_, body | _] = String.split(md, "# Asking Lili\n", parts: 2) ++ [""]
    [start, mid, choice | _] = String.split(body, "\n")
    assert start =~ "at the start"
    assert start =~ "questions:"
    assert mid =~ "hub_ask"
    assert mid =~ "non-blocking"
    assert mid =~ "blocking: false"
    assert mid =~ "recommended"
    assert mid =~ "meanwhile"
    assert mid =~ "in prose"
    assert choice =~ "not a question"
    assert choice =~ "hub_choice"
  end
end
