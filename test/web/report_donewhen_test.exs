defmodule PoliankaWeb.ReportDoneWhenTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias Polianka.Tools.Hub.Report
  alias PoliankaWeb.ReportLive.{Components, Model}

  @own %{posts: MapSet.new(), results: MapSet.new()}

  defp upd(items),
    do:
      Report.update(
        %{
          "session" => "s1",
          "rev" => 1,
          "title" => "s1",
          "blocks" => [%{"id" => "now", "kind" => "now", "rev" => 1}],
          "folded" => []
        },
        "s1",
        %{"ops" => [%{"op" => "set", "id" => "now", "done_when" => items}]},
        @own,
        "2026-11-23T20:00:00Z"
      )

  test "closing an item needs evidence of its need; dropping needs a reason" do
    assert {:error, e} = upd([%{"text" => "answer Q", "need" => "answer", "state" => "done"}])
    assert e =~ "closing needs evidence"
    assert {:error, e} = upd([%{"text" => "answer Q", "need" => "answer", "state" => "done", "evidence" => "abc"}])
    assert e =~ "claim id"
    assert {:error, e} = upd([%{"text" => "land it", "need" => "land", "state" => "done", "evidence" => "not-a-sha"}])
    assert e =~ "commit sha"
    assert {:error, e} = upd([%{"text" => "x", "state" => "dropped"}])
    assert e =~ "reason"
    assert {:error, e} = upd([%{"text" => "x", "need" => "fly"}])
    assert e =~ "need must be one of"
    # a legacy [text, true] pair is a close without evidence too
    assert {:error, _} = upd([["old style", true]])

    assert {:ok, %{doc: doc}} =
             upd([
               %{"text" => "answer Q", "need" => "answer", "state" => "done", "evidence" => "r_01ABC"},
               %{"text" => "land it", "need" => "land", "state" => "done", "evidence" => "1ca9c44"},
               %{"text" => "skip", "state" => "dropped", "note" => "moot after r_01ABC"},
               ["still open", false]
             ])

    [now] = doc["blocks"]
    assert Enum.map(now["done_when"], & &1["state"]) == ~w(done done dropped open)
    assert Report.gist(now) =~ "done 2/4"
  end

  test "a bare claim id as hub_claim returns it closes an answer item" do
    assert {:ok, %{doc: doc}} =
             upd([
               %{
                 "text" => "answer Q",
                 "need" => "answer",
                 "state" => "done",
                 "evidence" => "01M85YAQ4R4X1TV63EK4ZNGEHZ"
               }
             ])

    [now] = doc["blocks"]
    assert [%{"state" => "done"}] = now["done_when"]
  end

  test "finishing with items still open adds a note telling how to close them" do
    items = [%{"text" => "a", "need" => "land", "state" => "open"}]

    r = %{
      "session" => "s1",
      "rev" => 1,
      "title" => "s1",
      "blocks" => [%{"id" => "now", "kind" => "now", "rev" => 1}],
      "folded" => []
    }

    args = %{"result" => "all done", "ops" => [%{"op" => "set", "id" => "now", "done_when" => items}]}
    assert {:ok, %{notes: notes}} = Report.update(r, "s1", args, @own, "2026-11-23T20:00:00Z")
    assert Enum.any?(notes, &(&1 =~ "done_when item is still open"))
  end

  test "items come from the now block, else the spawn card; Access now follows the open needs" do
    now = %{
      "done_when" => [
        %{"text" => "a", "need" => "run", "state" => "open"},
        %{"text" => "b", "need" => "land", "state" => "done", "evidence" => "abc1234"}
      ]
    }

    dw = Model.done_when(now, %{"done_when" => ["ignored"]})
    assert Enum.map(dw, & &1["text"]) == ~w(a b)
    assert Model.access_now(dw, []) == "read · jobs"

    from_spawn = Model.done_when(nil, %{"done_when" => ["tests pass"]})
    assert from_spawn == [%{"text" => "tests pass", "state" => "open"}]
    assert Model.access_now(from_spawn, []) == nil
    assert Model.access_now([%{"text" => "x", "need" => "land", "state" => "open"}], []) == "read · commits"
  end

  test "Development renders Done when with marks, need tags, notes and Access now" do
    dw = [
      %{"text" => "answer Q", "need" => "answer", "state" => "done", "evidence" => "r_1"},
      %{"text" => "skip it", "state" => "dropped", "note" => "moot"},
      %{"text" => "run sweep", "need" => "run", "state" => "open"}
    ]

    html = render_component(&Components.dev/1, commits: [], checks: [], done_when: dw, access_now: "read · jobs")
    assert html =~ "Done when · 1 of 2"
    assert html =~ ~r/dw-done.*✓.*answer Q/s
    assert html =~ ~r/dw-dropped.*×.*skip it/s
    assert html =~ "dw-need"
    assert html =~ "moot"
    assert html =~ "Access now: read · jobs"
    refute html =~ "rp-commits"
  end
end
