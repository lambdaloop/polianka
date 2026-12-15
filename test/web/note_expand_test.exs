defmodule PoliankaWeb.NoteExpandTest do
  # a hub_note is one muted line in the chat: a click (or Enter) opens its whole text in place, a second click folds it
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.Read.Timeline
  alias PoliankaWeb.ReportLive.Model
  alias PoliankaWeb.SessionLive.Components

  @long "Plan: move the sidebar filters into one row, then split the header into two rows and check both widths before landing"

  defp note_card(root?, text) do
    post = %{
      "id" => "n1",
      "node" => "s1",
      "level" => "fyi",
      "takeaway" => @long,
      "text" => text,
      "created_at" => "2026-12-15T05:00:00Z"
    }

    items = Model.chat_items([post], [], [], notes: true)
    nid = if root?, do: "root", else: "s1"
    [c] = Timeline.build_cards(nid, root?, %{asks: [], grants: [], sessions: [], items: items}, fn _ -> "worker" end)
    c
  end

  test "a note row toggles open in place, with a keyboard-reachable button role and a small open-card link" do
    for root? <- [true, false] do
      c = note_card(root?, @long)
      assert c._card == :note
      html = render_component(&Components.chat_card/1, id: "cc", c: c)

      assert html =~ ~s(class="mnr cline note muted" data-xtoggle) or
               html =~ ~s(class="mnr cline note muted nt-rep" data-xtoggle)

      assert html =~ "x-open" and html =~ ~s(aria-expanded="false") and html =~ ~s(role="button") and
               html =~ ~s(tabindex="0")

      assert html =~ ~s(class="nt-open" phx-click="pop" phx-value-id="n1")
      assert html =~ @long
      # the takeaway is the whole note: no repeated body
      refute html =~ "nt-full"
    end
  end

  test "a note with a longer body shows that body when open" do
    html = render_component(&Components.chat_card/1, id: "cc", c: note_card(true, "First line.\n\nMore detail here."))
    assert html =~ ~s(<span class="nt-full">First line.)
    # a body that does not repeat the takeaway keeps both visible when open
    refute html =~ "nt-rep"
  end

  test "Enter toggles a note like a click, and the open note wraps its full text" do
    assert File.read!("priv/static/pop.js") =~ ~s([data-xtoggle][tabindex])
    css = File.read!("priv/static/core.css")
    assert css =~ ".cline.note.x-open .mnr-s{white-space:normal"
    assert css =~ ".cline.note.x-open .nt-full{display:block"
    assert css =~ ".cline.note.nt-rep.x-open .nt-tk{display:none}"
  end
end
