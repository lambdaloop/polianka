defmodule Polianka.Asks.PromptManagerFirstTest do
  # Lili 2026-12-03: a session's decisions about its own task go to its manager, not to her as a hub_ask card
  use ExUnit.Case, async: true

  test "the asks prompt sends a session's own-task decisions to the manager before any hub_ask" do
    md = File.read!("priv/prompts/asks.md")
    [_, first | _] = String.split(md, "# Asking Lili\n", parts: 2) ++ [""]
    first_bullet = first |> String.split("\n") |> hd()
    assert first_bullet =~ "not Lili's"
    assert first_bullet =~ "manager"
    assert first_bullet =~ "contact_parent"
    assert first_bullet =~ "hub_ask"
  end
end
