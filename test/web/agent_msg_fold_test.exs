defmodule PoliankaWeb.AgentMsgFoldTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.SessionLive.{Components, Notes}

  defp custom(text), do: %{entry_id: "x1", kind: "custom", body: %{custom_type: "polianka.msg", text: text, ts: "2026-11-22T18:00:00Z"}}

  test "manager → child message folds to one line with sender, receiver and first line" do
    html = render_component(&Components.entry/1, id: "e-x1", e: custom("[from jcode (manager)] Thanks, noted.\nSecond line with detail."), me: "jobs-dialog-a")
    assert html =~ ~s(<details class="entry mnr mnr-msg")
    refute html =~ " open"
    assert html =~ "jcode (manager) → jobs-dialog-a · Thanks, noted."
    assert html =~ "Second line with detail."
  end

  test "child → manager message folds, sender parsed from the polianka prefix" do
    t = ~s{[polianka] message from polianka-elixir (child; reply with hub_send to "polianka-elixir"): ready to hot-load abc123\nmore}
    nv = Notes.view("custom", "polianka.msg", t)
    assert nv.kind == :minor and nv.from == "polianka-elixir" and nv.summary == "ready to hot-load abc123"
    html = render_component(&Components.entry/1, id: "e-x1", e: custom(t), me: "jcode")
    assert html =~ "polianka-elixir → jcode · ready to hot-load abc123"
  end

  test "a relay of Lili's words stays unfolded" do
    nv = Notes.view("custom", "polianka.msg", "[from jcode (manager)] Lili 17:48: idle workers out of the count")
    assert nv.kind == :note
    html = render_component(&Components.entry/1, id: "e-x1", e: custom("[from jcode (manager)] Lili 17:48: idle workers out of the count"))
    assert html =~ "cnote" and html =~ "Message from jcode (manager)"
  end
end
