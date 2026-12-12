defmodule Polianka.Tools.Hub.StartQuestionsTest do
  @moduledoc "Questions any time: a mid-work hub_ask is a non-blocking card with a recommendation and meanwhile; one open card per question."
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub

  @topic "tp_startq"
  defp proj(sessions \\ [], extra \\ []) do
    at = "2024-11-20T00:00:00Z"

    ev = fn id, type, p ->
      %{
        "id" => id,
        "seq" => 0,
        "rowid" => 0,
        "type" => type,
        "topic" => @topic,
        "ts" => at,
        "received_at" => at,
        "payload" => p
      }
    end

    hello =
      ev.("hello", "topic.hello", %{
        "topic" => %{"id" => @topic, "name" => "t", "root_session" => "s_root", "host" => "h"}
      })

    spawned =
      for s <- sessions,
          do:
            ev.("sp_" <> s["id"], "session.spawned", %{
              "session" => Map.merge(%{"parent" => "s_root", "status" => "idle"}, s)
            })

    evs =
      for {type, p} <- extra,
          do: ev.("x_#{System.unique_integer([:positive])}", type, p)

    Enum.reduce([hello | spawned] ++ evs, Polianka.Projection.new(), &Polianka.Projection.apply(&2, &1))
  end

  defp ctx(frame, p \\ proj()) do
    Hub.ctx(
      Map.merge(%{"req_id" => "01JD5Z8K7Q0000000000000001", "session_id" => "s_c", "topic" => @topic}, frame),
      @topic,
      p
    )
  end

  @ask %{"takeaway" => "Which loss should the run use?", "options" => ["l1", "l2"], "recommended" => "l1"}

  @mid %{"actor" => "agent", "last_settled_at" => 1_700_000_000_000}
  @mw "I carry on with the l1 run meanwhile"

  test "a question after the first turn opens a non-blocking card and the session carries on" do
    a = Map.put(@ask, "meanwhile", @mw)
    assert {:ok, [ev], %{"text" => text, "details" => d}} = Hub.build("hub_ask", a, ctx(@mid))
    assert ev["type"] == "ask.created" and ev["payload"]["blocking"] == false
    assert d["blocking"] == false and text =~ "carry on meanwhile"

    assert {:ok, [ev2], _} = Hub.build("hub_ask", a, ctx(%{"last_settled_at" => "2024-11-20T00:00:00Z"}))
    assert ev2["payload"]["blocking"] == false
  end

  test "a mid-work question that blocks, says nothing about meanwhile or lacks a recommendation is refused" do
    a = Map.put(@ask, "meanwhile", @mw)

    assert {:error, "hub_ask: mid_work: a question in the middle" <> _} =
             Hub.build("hub_ask", Map.put(a, "blocking", true), ctx(@mid))

    assert {:error, "hub_ask: mid_work: meanwhile" <> _} = Hub.build("hub_ask", @ask, ctx(@mid))

    assert {:error, msg} = Hub.build("hub_ask", Map.delete(a, "recommended"), ctx(@mid))
    assert msg =~ "recommended: required"

    set = %{
      "takeaway" => "Two choices for the run",
      "meanwhile" => @mw,
      "questions" => [
        %{"id" => "loss", "question" => "Which loss?", "options" => ["l1", "l2"], "recommended" => "l1"},
        %{"id" => "lr", "question" => "Which rate?", "options" => ["a", "b"]}
      ]
    }

    assert {:error, msg} = Hub.build("hub_ask", set, ctx(@mid))
    assert msg =~ "questions[1].recommended: required"
  end

  test "the first turn, a turn Lili started, the manager, together pace and irreversible asks may still block" do
    b = Map.merge(@ask, %{"blocking" => true, "meanwhile" => "nothing else: blocked on this"})
    blocking = fn {:ok, [ev], _} -> ev["payload"]["blocking"] end
    assert blocking.(Hub.build("hub_ask", b, ctx(%{})))
    assert blocking.(Hub.build("hub_ask", b, ctx(%{"actor" => "human", "last_settled_at" => 1})))
    assert blocking.(Hub.build("hub_ask", b, ctx(%{"session_id" => "s_root", "last_settled_at" => 1})))

    p = proj([%{"id" => "s_c", "name" => "c", "settings" => %{"pace" => "together"}}])
    assert blocking.(Hub.build("hub_ask", b, ctx(%{"last_settled_at" => 1}, p)))

    irr = Map.put(@ask, "irreversible_class", "publish")
    refute match?({:error, "hub_ask: mid_work" <> _}, Hub.build("hub_ask", irr, ctx(%{"last_settled_at" => 1})))
  end

  defp open_ask(id, o \\ %{}) do
    {"ask.created",
     Map.merge(
       %{
         "id" => id,
         "session" => "s_c",
         "node" => "s_c",
         "status" => "open",
         "takeaway" => "Which loss should the run use?"
       },
       o
     )}
  end

  test "the same question while one is open is refused, naming it; supersedes or a closed one lets it through" do
    a = Map.merge(@ask, %{"takeaway" => "  which LOSS   should the run use ", "meanwhile" => @mw})
    p = proj([], [open_ask("a_old")])
    assert {:error, msg} = Hub.build("hub_ask", a, ctx(@mid, p))
    assert msg =~ "duplicate: ask a_old is already open" and msg =~ ~s(supersedes: "a_old")

    assert {:ok, evs, _} = Hub.build("hub_ask", Map.put(a, "supersedes", "a_old"), ctx(@mid, p))
    assert Enum.any?(evs, &(&1["type"] == "ask.cancelled" and &1["payload"]["ask"] == "a_old"))

    closed = proj([], [open_ask("a_old"), {"ask.answered", %{"ask" => "a_old", "answer" => %{"option" => "l1"}}}])
    assert {:ok, _, _} = Hub.build("hub_ask", a, ctx(@mid, closed))

    other = proj([], [open_ask("a_x", %{"session" => "s_other", "node" => "s_other"})])
    assert {:ok, _, _} = Hub.build("hub_ask", a, ctx(@mid, other))

    set =
      proj([], [
        open_ask("a_set", %{
          "takeaway" => "Run setup",
          "questions" => [%{"id" => "q", "question" => "Which loss should the run use?"}]
        })
      ])

    assert {:error, "hub_ask: duplicate: ask a_set" <> _} = Hub.build("hub_ask", a, ctx(@mid, set))
  end
end
