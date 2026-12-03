defmodule Polianka.Projection.ManagerRouteTest do
  # a kid's build spec card and its access card reach the topic's manager: Lili's inbox gets a muted fyi line,
  # not a card she must answer. A spec stays Lili's when the topic turns specs_to_manager off or she reopened it.
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Projection.Db

  defp ev(type, payload) do
    %{
      "id" => "e_" <> Integer.to_string(System.unique_integer([:positive])),
      "topic" => "t_1",
      "seq" => nil,
      "node" => "s_kid",
      "gen" => 1,
      "ts" => "2026-12-01T00:00:00.000Z",
      "received_at" => "2026-12-01T00:00:00.000Z",
      "type" => type,
      "class" => nil,
      "takeaway" => nil,
      "origin" => "ext",
      "v" => 1,
      "payload" => payload
    }
  end

  defp topic(settings), do: Db.replace(Projection.new(), "topics", %{"id" => "t_1", "settings" => settings})

  defp ask(st, payload), do: Projection.apply(st, ev("ask.created", payload))

  defp spec(id, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "node" => "s_kid",
        "status" => "open",
        "takeaway" => "Approve build spec: Jobs sheet",
        "irreversible_class" => "build_spec",
        "blocking" => true,
        "options" => [%{"id" => "approve", "label" => "Approve"}, %{"id" => "reject", "label" => "Reject"}]
      },
      extra
    )
  end

  defp floor(st, source_id) do
    [row] = st |> Projection.rows("inbox_items") |> Enum.filter(&(&1["source_id"] == source_id))
    row["floor_priority"]
  end

  test "a kid's build spec goes to the topic's manager: Lili gets a muted fyi line" do
    st = topic(%{}) |> ask(spec("a_spec1"))
    assert floor(st, "a_spec1") == "fyi"
  end

  test "a build spec stays Lili's when the topic turns specs_to_manager off, or she reopened it" do
    assert floor(topic(%{"specs_to_manager" => false}) |> ask(spec("a_spec2")), "a_spec2") == "soon"
    assert floor(topic(%{}) |> ask(spec("a_spec3", %{"reopened" => true})), "a_spec3") == "soon"
  end

  test "a kid's access card routed to the manager is a muted fyi line; an unrouted one stays on Lili's list" do
    routed =
      spec("a_acc1", %{
        "irreversible_class" => "access",
        "blocking" => false,
        "takeaway" => "kid asks for write access",
        "access" => %{"route" => "manager", "session_name" => "kid"}
      })

    assert floor(topic(%{}) |> ask(routed), "a_acc1") == "fyi"

    lili = Map.put(routed, "id", "a_acc2") |> Map.put("access", %{"session_name" => "kid"})
    refute floor(topic(%{}) |> ask(lili), "a_acc2") == "fyi"
  end

  describe "the spec ask row itself (every Lili-facing list reads it, not only the inbox item)" do
    alias Polianka.Projection.Inbox

    defp row(st, id), do: Db.get(st, "asks", id)

    test "a build spec row is manager-routed, open or answered, and for_lili drops it" do
      st = topic(%{}) |> ask(spec("a_r1"))
      assert row(st, "a_r1")["access"]["route"] == "manager"
      assert Inbox.manager_routed?(row(st, "a_r1"))
      assert Inbox.for_lili([row(st, "a_r1")]) == []

      st = Projection.apply(st, ev("ask.answered", %{"ask" => "a_r1", "answer" => %{"option" => "approve"}}))
      assert row(st, "a_r1")["status"] == "answered"
      assert Inbox.for_lili([row(st, "a_r1")]) == []
    end

    test "a spec row made before the route was stamped is still the manager's" do
      assert Inbox.manager_routed?(%{"id" => "a_old", "irreversible_class" => "build_spec", "status" => "answered"})
    end

    test "a spec stays on Lili's list when the topic turns specs_to_manager off, or she reopened it" do
      off = topic(%{"specs_to_manager" => false}) |> ask(spec("a_r2"))
      refute Inbox.manager_routed?(row(off, "a_r2"))
      assert [%{"id" => "a_r2"}] = Inbox.for_lili([row(off, "a_r2")])

      re = topic(%{}) |> ask(spec("a_r3", %{"reopened" => true}))
      assert row(re, "a_r3")["reopened"] == true
      refute Inbox.manager_routed?(row(re, "a_r3"))
    end

    defp fast(id, extra \\ %{}) do
      Map.merge(
        %{
          "id" => id,
          "node" => "s_kid",
          "status" => "open",
          "takeaway" => "Small fix started: x",
          "blocking" => false,
          "gate" => %{"module" => "spec", "fast" => true},
          "options" => [%{"id" => "approve", "label" => "Fine"}, %{"id" => "reject", "label" => "Needs a full spec"}]
        },
        extra
      )
    end

    test "a builder's small-fix review card goes to the manager, like a build spec" do
      st = topic(%{}) |> ask(fast("a_f1"))
      assert row(st, "a_f1")["access"]["route"] == "manager"
      assert Inbox.manager_routed?(row(st, "a_f1"))
      assert Inbox.for_lili([row(st, "a_f1")]) == []
      assert floor(st, "a_f1") == "fyi"
    end

    test "a small-fix card stays Lili's when the topic turns specs_to_manager off" do
      st = topic(%{"specs_to_manager" => false}) |> ask(fast("a_f2"))
      refute Inbox.manager_routed?(row(st, "a_f2"))
      assert [%{"id" => "a_f2"}] = Inbox.for_lili([row(st, "a_f2")])
    end

    test "other review and question cards are not small-fix cards and stay Lili's" do
      plain = fast("a_f3", %{"gate" => %{"module" => "spec"}})
      other = fast("a_f4", %{"gate" => %{"module" => "files", "fast" => true}})

      question = %{
        "id" => "a_f5",
        "node" => "s_kid",
        "status" => "open",
        "takeaway" => "Which one?",
        "blocking" => true
      }

      st = Enum.reduce([plain, other, question], topic(%{}), &ask(&2, &1))

      for id <- ~w(a_f3 a_f4 a_f5) do
        refute Inbox.manager_routed?(row(st, id)), id
        assert [%{"id" => ^id}] = Inbox.for_lili([row(st, id)])
      end
    end

    test "a session-start access card is still Lili's" do
      start = spec("a_r4", %{"irreversible_class" => "access", "access" => %{"op" => "start"}})
      st = topic(%{}) |> ask(start)
      refute Inbox.manager_routed?(row(st, "a_r4"))
      assert [%{"id" => "a_r4"}] = Inbox.for_lili([row(st, "a_r4")])
    end
  end
end
