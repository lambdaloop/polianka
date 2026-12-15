defmodule PoliankaWeb.MessageAttachTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.SessionLive.Components, as: C

  @img String.duplicate("a", 64)
  @pdf String.duplicate("b", 64)
  @atts [
    %{"sha256" => @img, "name" => "shot.png", "bytes" => 51_200, "mime" => "image/png"},
    %{"sha256" => @pdf, "name" => "paper.pdf", "bytes" => 3_400_000, "mime" => "application/pdf"},
    %{"sha256" => String.duplicate("c", 64), "name" => "data.csv", "bytes" => 812, "mime" => "text/csv"}
  ]

  defp user(body),
    do:
      rendered_to_string(
        C.entry(%{
          id: "e-1",
          e: %{kind: "user", text: "look", ts: "2026-12-15T11:00:00Z", body: body},
          q: false,
          me: "s",
          nid: "n_1",
          __changed__: nil
        })
      )

  test "her bubble shows image thumbnails at a fixed size and file chips with name and size" do
    html = user(%{"text" => "look", "actor" => "human", "attachments" => @atts})
    assert html =~ ~s(<div class="timgs tatt">)
    assert html =~ ~s(href="/blob/#{@img}")
    assert html =~ ~s(src="/blob/#{@img}/d/thumb480" width="120" height="120")
    # a PDF opens in a tab, a CSV downloads under its own name
    assert html =~ ~r{class="tfile" href="/blob/#{@pdf}"[^>]*title="paper.pdf"}
    refute html =~ ~r{href="/blob/#{@pdf}"[^>]*download=}
    assert html =~ ~r|href="/blob/c{64}"[^>]*download="data.csv"|
    assert html =~ ~s(<span class="tf-n">paper.pdf</span><span class="tf-s">3.2 MB</span>)
    assert html =~ ~s(<span class="tf-s">812 B</span>)
  end

  test "older messages without attachments render as before, and junk entries are dropped" do
    html = user(%{"text" => "look"})
    refute html =~ "tatt" or html =~ "tfiles"
    html = user(%{"text" => "look", "attachments" => [%{"sha256" => "nope"}, "x", nil]})
    refute html =~ "tatt" or html =~ "tfiles"
  end

  test "the bubble shows them while sending, before the row lands" do
    html =
      rendered_to_string(
        C.pend_entry(%{
          p: %{idem: "i1", text: "look", mode: :prompt, state: :sending, at: 1, atts: @atts},
          __changed__: nil
        })
      )

    assert html =~ ~s(<div class="timgs tatt">) and html =~ "paper.pdf"
  end

  test "the boxes have fixed sizes so loading never moves the chat" do
    css = File.read!("priv/static/core.css")
    assert css =~ ".timgs.tatt img{width:120px;height:120px;"
    assert css =~ ".tfile{display:inline-flex;align-items:center;gap:8px;max-width:100%;min-width:0;height:36px;"
  end
end
