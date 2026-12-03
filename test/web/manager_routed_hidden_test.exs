defmodule PoliankaWeb.ManagerRoutedHiddenTest do
  use ExUnit.Case, async: true

  alias Polianka.Projection.Inbox
  alias PoliankaWeb.InboxLive
  alias PoliankaWeb.Read.{PagesB, Timeline}
  alias PoliankaWeb.TopicLive.Overview

  # an access request the topic's access routes to the manager: it is the manager's, never Lili's
  defp ask(id, status, route) do
    %{
      "id" => id,
      "status" => status,
      "kind" => "question",
      "node" => "s1",
      "session" => "s1",
      "created_at" => "2026-12-03T04:30:00Z",
      "closed_at" => if(status == "open", do: nil, else: "2026-12-03T04:34:13Z"),
      "takeaway" => "access #{id}",
      "access" => %{"op" => "grant", "route" => route}
    }
  end

  defp item(ask_id) do
    %{
      "id" => "i_" <> ask_id,
      "state" => "open",
      "source_type" => "ask",
      "source_id" => ask_id,
      "node" => "s1",
      "topic" => "t",
      "created_at" => "2026-12-03T04:30:00Z",
      "takeaway" => "access #{ask_id}"
    }
  end

  for status <- ["open", "answered"] do
    test "a #{status} manager-routed access ask is absent from the session and manager pages" do
      mine = ask("m", unquote(status), "manager")
      lili = ask("l", unquote(status), nil)

      for root? <- [true, false], page <- ["s1", "r"] do
        sel = Timeline.select([mine, lili], page, root?)
        ids = Enum.map(sel.open ++ sel.decided, & &1["id"])
        refute "m" in ids
      end

      # a card that really needs Lili is still drawn
      sel = Timeline.select([mine, lili], "r", true)
      assert "l" in Enum.map(sel.open ++ sel.decided, & &1["id"])
    end

    test "a #{status} manager-routed access ask is absent from the Needs you model" do
      mine = ask("m", unquote(status), "manager")
      lili = ask("l", unquote(status), nil)
      asks = [mine, lili]

      items =
        for it <- [item("m"), item("l")] do
          a = Enum.find(asks, &(&1["id"] == it["source_id"]))
          it |> Map.put("ask", a) |> Map.put("type", InboxLive.card_type(it, a))
        end

      sec = InboxLive.sections(items, asks, %{}, 0)
      shown = Enum.map(sec.decide ++ sec.approve ++ sec.answered, &(&1["id"] || &1[:id]))
      refute Enum.any?(shown, &(&1 in ["i_m", "m"]))
    end

    test "a #{status} manager-routed access ask does not wait on Lili on the topic page" do
      asks = [ask("m", unquote(status), "manager"), ask("l", unquote(status), nil)]
      w = [item("m"), item("l")] |> Inbox.items_for_lili(asks) |> Overview.waits(%{"s1" => "build"})
      refute Enum.any?(w, &(&1.id == "i_m"))
      assert Enum.any?(w, &(&1.id == "i_l"))
    end
  end

  test "a plain answered question routed to the manager is not in the answered list" do
    plain = %{"id" => "p", "status" => "answered", "closed_at" => "1970-01-01T00:00:00Z", "route" => "manager"}
    assert InboxLive.sections([], [plain], %{}, 0).answered == []
    assert [%{id: "q"}] = InboxLive.sections([], [Map.put(plain, "id", "q") |> Map.delete("route")], %{}, 0).answered
  end

  test "the open-ask count in the topic snapshot leaves out manager-routed asks" do
    tabs = %{"asks" => [ask("m", "open", "manager"), ask("l", "open", nil)]}
    assert {"inbox_open", 1} in PagesB.snapshot(tabs)
  end

  test "the predicate sees the route in the access map or at the top level" do
    assert Inbox.manager_routed?(%{"access" => %{"route" => "manager"}})
    assert Inbox.manager_routed?(%{"route" => "manager"})
    refute Inbox.manager_routed?(%{"access" => %{"op" => "start"}})
    refute Inbox.manager_routed?(nil)
    assert [%{"id" => "l"}] = Inbox.for_lili([ask("m", "open", "manager"), ask("l", "open", nil)])
  end
end
