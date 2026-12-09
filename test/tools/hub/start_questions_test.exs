defmodule Polianka.Tools.Hub.StartQuestionsTest do
  @moduledoc "Questions only at a task start: hub_ask is refused mid-work; every hub_spawn needs a brief and a start card."
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub

  @topic "tp_startq"
  defp proj(sessions \\ []) do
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

    Enum.reduce([hello | spawned], Polianka.Projection.new(), &Polianka.Projection.apply(&2, &1))
  end

  defp ctx(frame, p \\ proj()) do
    Hub.ctx(
      Map.merge(%{"req_id" => "01JD5Z8K7Q0000000000000001", "session_id" => "s_c", "topic" => @topic}, frame),
      @topic,
      p
    )
  end

  @ask %{"takeaway" => "Which loss should the run use?", "options" => ["l1", "l2"], "recommended" => "l1"}

  test "a question after the first turn, in a turn the session started, is refused with the hub_choice hint" do
    assert {:error, msg} =
             Hub.build("hub_ask", @ask, ctx(%{"actor" => "agent", "last_settled_at" => 1_700_000_000_000}))

    assert msg =~ "mid_work" and msg =~ "hub_choice"
    assert {:error, _} = Hub.build("hub_ask", @ask, ctx(%{"last_settled_at" => "2024-11-20T00:00:00Z"}))
  end

  test "the first turn, a turn Lili started, the manager, together pace and irreversible asks may ask" do
    assert {:ok, _, _} = Hub.build("hub_ask", @ask, ctx(%{}))
    assert {:ok, _, _} = Hub.build("hub_ask", @ask, ctx(%{"actor" => "human", "last_settled_at" => 1}))
    assert {:ok, _, _} = Hub.build("hub_ask", @ask, ctx(%{"session_id" => "s_root", "last_settled_at" => 1}))

    p = proj([%{"id" => "s_c", "name" => "c", "settings" => %{"pace" => "together"}}])
    assert {:ok, _, _} = Hub.build("hub_ask", @ask, ctx(%{"last_settled_at" => 1}, p))

    irr = Map.put(@ask, "irreversible_class", "publish")
    refute match?({:error, "hub_ask: mid_work" <> _}, Hub.build("hub_ask", irr, ctx(%{"last_settled_at" => 1})))
  end
end
