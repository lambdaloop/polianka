defmodule PoliankaWeb.ClaimsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  import Phoenix.Component, only: [sigil_H: 2]
  alias PoliankaWeb.ReportLive.{Model, Components}

  test "claim_of: versions oldest first, legacy chains read as revised/migrated, ruled out keeps its reason" do
    old = %{"id" => "r1", "claim" => "first", "created_at" => "2026-11-21T08:00:00Z"}
    mid = %{"id" => "r2", "claim" => "second", "created_at" => "2026-11-21T09:00:00Z"}

    head = %{
      "id" => "r3",
      "claim" => "third",
      "created_at" => "2026-11-21T10:00:00Z",
      "older" => [mid, old],
      "detail" => %{
        "version_kind" => "narrowed",
        "reason" => "only holds for 6 cameras",
        "title" => "Six cameras win",
        "limitations" => ["one rig", ""],
        "state" => "ruled_out"
      }
    }

    c = Model.claim_of(head)
    assert c.title == "Six cameras win" and c.v == 3 and c.limitations == ["one rig"]

    assert [
             %{v: 1, kind: nil},
             %{v: 2, kind: "revised", reason: "migrated"},
             %{v: 3, kind: "narrowed", reason: "only holds for 6 cameras"}
           ] = c.versions

    assert c.state == "ruled_out" and c.reason == "only holds for 6 cameras"
  end

  defp it(id, cl, opts \\ []) do
    %{
      id: id,
      cl:
        Map.merge(
          %{
            title: "t#{id}",
            summary: nil,
            method: nil,
            limitations: [],
            ruled_out: [],
            label: nil,
            state: "current",
            reason: nil,
            v: 1,
            versions: []
          },
          cl
        ),
      imgs: opts[:imgs] || [],
      vids: opts[:vids] || [],
      thumb: opts[:thumb],
      key: opts[:key] || false,
      new: false,
      at: "2026-11-21T10:00:00Z",
      status: "accepted"
    }
  end

  test "claims list: key claim with a figure shows a carousel, ruled out is struck with its reason, video does not autoplay" do
    th = %{src: "/blob/x/d/thumb480", view: "/blob/x/d/view1600", full: "/blob/x", caption: nil, video: false}

    cl = [
      it("k", %{title: "key one", v: 2}, key: true, thumb: th, imgs: [%{}]),
      it("o", %{title: "gone", state: "ruled_out", reason: "jitter persists"}),
      it("v", %{title: "moving"}, vids: [%{"blob" => "vb", "caption" => "walk"}])
    ]

    assigns = %{cl: cl}
    html = rendered_to_string(~H"<Components.claims cl={@cl} />")
    assert html =~ "2 current · 1 ruled out"
    assert html =~ ~r/class="cl key car[^"]*"[^>]*data-id="k"/
    refute html =~ "big"
    assert html =~ ~s(class="p-car")
    assert html =~ "v2"
    assert html =~ "<s>gone</s>" and html =~ "jitter persists"
    assert html =~ ~s(<video preload="none" muted playsinline poster="/blob/vb/d/poster" src="/blob/vb/d/stream")
    refute html =~ "autoplay" or html =~ "loop"
    assert html =~ ~s(data-video="/blob/vb/d/stream") and html =~ ~s(href="/blob/vb")
  end

  test "popup figures are one carousel row of thumbnails, images then videos, each opening the lightbox" do
    it = %{
      takeaway: "t",
      imgs: [%{"blob" => "a1", "caption" => "first"}, %{"blob" => "a2"}],
      vids: [%{"blob" => "v1", "caption" => "clip"}]
    }

    html = render_component(&Components.carousel/1, it: it)
    assert html =~ ~s(class="p-car")
    assert length(Regex.scan(~r/class="pc-t/, html)) == 3
    assert html =~ ~s(/blob/a1/d/thumb480) and html =~ ~s(data-video="/blob/v1/d/stream") and html =~ "3 figures"
    refute html =~ "autoplay"
    [_, after_img] = String.split(html, "a2/d/thumb480", parts: 2)
    assert after_img =~ "v1"
  end
end
