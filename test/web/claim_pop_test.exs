defmodule PoliankaWeb.ClaimPopTest do
  # Every claim opens on click: a claim the page did not load (an older card, a "claim narrowed"
  # line, the Overview, a table card) is read by its id and shown in the popup.
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.{CardPop, ClaimLookup}
  alias PoliankaWeb.ReportLive.Components
  alias PoliankaWeb.TableLive.View

  @posts [
    %{
      "id" => "p1",
      "node" => "s1",
      "takeaway" => "first try",
      "level" => "fyi",
      "created_at" => "2026-12-01T10:00:00Z"
    },
    %{
      "id" => "p2",
      "node" => "s1",
      "takeaway" => "forecast halves error",
      "level" => "fyi",
      "created_at" => "2026-12-01T11:00:00Z"
    },
    %{
      "id" => "p9",
      "node" => "s9",
      "takeaway" => "other session",
      "level" => "fyi",
      "created_at" => "2026-12-01T11:00:00Z"
    }
  ]
  @results [
    %{
      "id" => "r1",
      "post" => "p1",
      "node" => "s1",
      "claim" => "forecast halves error",
      "status" => "accepted",
      "created_at" => "2026-12-01T10:00:00Z"
    },
    %{
      "id" => "r2",
      "post" => "p2",
      "node" => "s1",
      "claim" => "narrower: only on held-out flies",
      "status" => "accepted",
      "supersedes" => "r1",
      "detail" => %{"version_kind" => "narrowed", "reason" => "train flies leak"},
      "created_at" => "2026-12-01T11:00:00Z"
    }
  ]
  @atts [
    %{
      "post" => "p2",
      "idx" => 0,
      "blob" => "sha256:" <> String.duplicate("a", 64),
      "kind" => "image",
      "mime" => "image/png"
    }
  ]

  defmodule Stub do
    @moduledoc false
    def table(tid, t), do: table(tid, t, [])

    def table("t1", t, opts) do
      rows = Map.get(%{"posts" => :posts, "results" => :results, "attachments" => :atts}, t)
      all = if rows, do: :persistent_term.get({__MODULE__, rows}, []), else: []
      {:ok, Enum.filter(all, &hit?(&1, opts[:where] || []))}
    end

    def table(_, _, _), do: {:ok, []}

    defp hit?(row, where), do: Enum.all?(where, fn {k, v} -> row[k] in List.wrap(v) end)
  end

  setup do
    :persistent_term.put({Stub, :posts}, @posts)
    :persistent_term.put({Stub, :results}, @results)
    :persistent_term.put({Stub, :atts}, @atts)
    prev = Polianka.Config.get(:test_web_read)
    Polianka.Config.put_test(:test_web_read, Stub)
    on_exit(fn -> Polianka.Config.put_test(:test_web_read, prev) end)
  end

  defp read(:table, [tid, t, opts]), do: Stub.table(tid, t, opts)

  test "a claim is found by its id, its narrowed line or an older version (at that version), and bad ids find nothing" do
    assert %{id: "r2"} = ClaimLookup.item("r2", "t1", &read/2)
    assert %{id: "r2"} = ClaimLookup.item("r2-change", "t1", &read/2)
    assert %{id: "r1", cl: %{posted: 1, v: 2}} = ClaimLookup.item("r1", "t1", &read/2)
    assert ClaimLookup.item("nope", "t1", &read/2) == nil
    assert ClaimLookup.item("r2", "t2", &read/2) == nil
    assert ClaimLookup.item("r2 or 1=1", "t1", &read/2) == nil
    assert ClaimLookup.item(nil, "t1", &read/2) == nil
    assert ClaimLookup.item(%{"id" => "r2"}, "t1", &read/2) == nil
  end

  test "a claim outside the page's cards opens in the popup and joins its sequence" do
    s = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, tid: "t1", cards: [], card_pop: nil, card_extra: nil}}
    {:halt, s} = CardPop.event("pop", %{"id" => "r2-change"}, s)
    assert s.assigns.card_pop == "r2"
    {:halt, s} = CardPop.event("pop", %{"id" => "p9"}, s)
    assert s.assigns.card_pop == "p9"
    assert Enum.map(s.assigns.card_extra, & &1.id) == ["p9", "r2"]
    {:halt, s} = CardPop.event("popkey", %{"key" => "ArrowLeft"}, s)
    assert s.assigns.card_pop in ["r2", "p9"]
    html = render_component(&CardPop.popup/1, cards: [], pop: "r2", extra: s.assigns.card_extra)
    assert html =~ ~s(data-open="r2") and html =~ "held-out flies"
    # a page with no topic of its own (the table) names it in the click
    s0 = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, cards: [], card_pop: nil, card_extra: nil}}
    {:halt, s1} = CardPop.event("pop", %{"id" => "r2", "t" => "t1"}, s0)
    assert s1.assigns.card_pop == "r2"
    {:halt, s2} = CardPop.event("pop", %{"id" => "nope", "t" => "t1"}, s0)
    assert s2.assigns.card_pop == nil
  end

  test "claim text on the Research tab, chat note lines and table cards carry the click" do
    c = %{
      id: "c1",
      text: "forecast halves error",
      result: %{id: "r2", status: "accepted", word: "accepted"},
      mark: nil,
      evidence: [],
      confidence: nil,
      label: "observed"
    }

    html = render_component(&Components.claim/1, c: c)
    assert html =~ ~s(class="rp-ctext" phx-click="pop" phx-value-id="r2")
    html = render_component(&Components.claim/1, c: %{c | result: nil})
    assert html =~ ~s(phx-click="ev" phx-value-id="c1")

    src = File.read!("lib/polianka_web/live/session_live/components.ex")
    assert src =~ ~s(class="mnr cline note muted" title={@row[:text]} phx-click="pop" phx-value-id={@row.id})
    assert src =~ ~s(phx-click="pop" phx-value-id={@row.id} role="button")

    assert View.card_claims(@results, @atts) == %{"s1" => "r2"}
    assert View.card_claims([hd(@results) |> Map.put("post", "px")], []) == %{"s1" => "r1"}
    assert View.card_claims(nil, []) == %{}
  end
end
