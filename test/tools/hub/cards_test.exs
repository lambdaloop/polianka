defmodule Polianka.Tools.Hub.CardsTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Tools.Hub

  @topic "t_cards"

  defp ctx(n \\ 1),
    do:
      Hub.ctx(
        %{"req_id" => "01JD5Z8K7Q00000000000000#{n}0", "session_id" => "s_c", "topic" => @topic},
        @topic,
        Projection.new()
      )

  defp fold(evs, st \\ Projection.new()),
    do: Enum.reduce(evs, st, &Projection.apply(&2, Map.merge(&1, %{"topic" => @topic, "seq" => 1})))

  defp card(st), do: st |> Projection.rows("session_cards") |> Enum.find(&(&1["sid"] == "s_c"))

  test "hub_brief builds one brief event and refuses non-text" do
    assert {:ok, [ev], _} = Hub.build("hub_brief", %{"text" => "  Builds the  table. ", "why" => "start"}, ctx())
    assert ev["type"] == "card.brief_set"
    assert ev["payload"] == %{"sid" => "s_c", "text" => "Builds the table.", "why" => "start", "by" => "agent"}

    for bad <- [
          %{"text" => %{"a" => 1}},
          %{"text" => ["x"]},
          %{"text" => nil},
          %{"text" => "  "},
          %{"text" => "ok", "why" => 3}
        ] do
      assert {:error, _} = Hub.build("hub_brief", bad, ctx())
    end
  end

  test "hub_approach: set, switch and related become separate events; bad shapes refused" do
    args = %{
      "trying" => "fit on the GPU",
      "next" => "run 3 seeds",
      "switch" => %{"was" => "CPU", "now" => "GPU", "why" => "10x faster"},
      "related" => ["fit-sweep", "fit-sweep"]
    }

    assert {:ok, evs, %{"text" => t}} = Hub.build("hub_approach", args, ctx())
    assert Enum.map(evs, & &1["type"]) == ~w(card.approach_set card.approach_switched card.related_set)
    assert t =~ "switch recorded"
    assert length(Enum.uniq_by(evs, & &1["id"])) == 3
    assert List.last(evs)["payload"]["related"] == ["fit-sweep"]

    for bad <- [
          %{},
          %{"trying" => %{"x" => 1}},
          %{"how" => ["a"]},
          %{"switch" => "CPU to GPU"},
          %{"switch" => %{"was" => "a", "now" => "b"}},
          %{"switch" => %{"was" => "a", "now" => ["b"], "why" => "c"}},
          %{"related" => "fit-sweep"},
          %{"related" => [1, 2]}
        ] do
      assert {:error, _} = Hub.build("hub_approach", bad, ctx()), inspect(bad)
    end
  end

  test "hub_choice needs 2-5 text options and chosen among them" do
    ok = %{"text" => "Which plot", "options" => ["bar", "line"], "chosen" => "line", "why" => "trend"}
    assert {:ok, [ev], %{"details" => %{"choice_id" => cid}}} = Hub.build("hub_choice", ok, ctx())
    assert ev["payload"]["cid"] == cid and ev["payload"]["options"] == ["bar", "line"]

    for bad <- [
          %{ok | "chosen" => "pie"},
          %{ok | "options" => ["bar"]},
          %{ok | "options" => "bar, line"},
          %{ok | "options" => ["bar", %{"x" => 1}]},
          %{ok | "options" => ["bar", "bar"]},
          %{ok | "text" => nil},
          Map.delete(ok, "chosen")
        ] do
      assert {:error, _} = Hub.build("hub_choice", bad, ctx()), inspect(bad)
    end
  end

  test "hub_picture takes only a prepared image blob from a path" do
    pic = %{"kind" => "image", "blob" => "sha256:abc", "mime" => "image/png", "name" => "p.png"}
    assert {:ok, [ev], _} = Hub.build("hub_picture", %{"path" => "p.png", "picture" => pic, "caption" => "now"}, ctx())
    assert ev["payload"] == %{"sid" => "s_c", "blob" => "sha256:abc", "caption" => "now", "mime" => "image/png"}

    assert {:error, _} = Hub.build("hub_picture", %{"picture" => pic}, ctx())
    assert {:error, _} = Hub.build("hub_picture", %{"path" => "a.csv", "picture" => %{pic | "kind" => "table"}}, ctx())
    assert {:error, _} = Hub.build("hub_picture", %{"path" => "p.png", "picture" => Map.delete(pic, "blob")}, ctx())
    assert {:error, _} = Hub.build("hub_picture", %{"path" => "p.png", "picture" => pic, "caption" => ["x"]}, ctx())
  end

  test "one session_cards row folds brief edits, approach switch, picture history and choice with pick" do
    {:ok, b1, _} = Hub.build("hub_brief", %{"text" => "First brief"}, ctx(1))
    {:ok, a1, _} = Hub.build("hub_approach", %{"trying" => "A", "how" => "slowly"}, ctx(2))

    {:ok, a2, _} =
      Hub.build(
        "hub_approach",
        %{"trying" => "B", "switch" => %{"was" => "A", "now" => "B", "why" => "A failed"}},
        ctx(3)
      )

    pic = fn b -> %{"path" => "p.png", "picture" => %{"kind" => "image", "blob" => b}} end
    {:ok, p1, _} = Hub.build("hub_picture", pic.("sha256:one"), ctx(4))
    {:ok, p2, _} = Hub.build("hub_picture", pic.("sha256:two"), ctx(5))

    {:ok, [c1], %{"details" => %{"choice_id" => cid}}} =
      Hub.build("hub_choice", %{"text" => "Plot", "options" => ["bar", "line"], "chosen" => "line"}, ctx(6))

    lili = [
      %{
        "id" => "e_b2",
        "ts" => "2026-12-09T00:00:00Z",
        "type" => "card.brief_set",
        "payload" => %{"sid" => "s_c", "text" => "Lili brief", "by" => "lili"}
      },
      %{
        "id" => "e_pk",
        "ts" => "2026-12-09T00:00:01Z",
        "type" => "card.choice_picked",
        "payload" => %{"sid" => "s_c", "cid" => cid, "option" => "bar", "by" => "lili"}
      }
    ]

    row = card(fold(b1 ++ a1 ++ a2 ++ p1 ++ p2 ++ [c1] ++ lili))
    assert row["topic"] == @topic
    assert row["brief"] == "Lili brief"
    assert Enum.map(row["briefs"], & &1["by"]) == ["lili", "agent"]
    assert row["approach"] == %{"trying" => "B", "how" => "slowly"}
    assert [%{"was" => "A", "now" => "B", "why" => "A failed"}] = row["switches"]
    assert row["picture"]["blob"] == "sha256:two"
    assert Enum.map(row["pictures"], & &1["blob"]) == ["sha256:one"]
    assert [%{"cid" => ^cid, "chosen" => "line", "picked" => %{"option" => "bar", "by" => "lili"}}] = row["choices"]
  end

  test "card events without a session id change nothing" do
    st =
      fold([%{"id" => "x", "ts" => "2026-12-09T00:00:00Z", "type" => "card.brief_set", "payload" => %{"text" => "x"}}])

    assert Projection.rows(st, "session_cards") == []
  end
end
