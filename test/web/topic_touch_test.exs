defmodule PoliankaWeb.TopicTouchTest do
  # one ETS table + the event store's meta: serial
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Sidebar, TopicTouch}

  setup_all do
    PoliankaWeb.Fixtures.start_core()
    :ok
  end

  setup do
    Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), "topic:touched", "{}")
    TopicTouch.reset()
    :ok
  end

  defp t(id, newest), do: %{id: id, newest: newest}

  test "topics Lili acted in come first, newest touch first; the rest keep the newest-session order" do
    side = [t("a", "2026-12-09T10:00"), t("b", "2026-12-09T09:00"), t("c", "2026-12-09T08:00"), t("d", nil)]
    assert Enum.map(TopicTouch.sort(side), & &1.id) == ~w(a b c d)

    TopicTouch.touch("c", 100)
    TopicTouch.touch("b", 200)
    assert Enum.map(TopicTouch.sort(side), & &1.id) == ~w(b c a d)

    # an older time never moves a topic back
    TopicTouch.touch("b", 50)
    assert TopicTouch.all()["b"] == 200
  end

  test "a page keeps the order it opened with; a topic new to the page goes on top; the next load sorts again" do
    side = [t("a", "3"), t("b", "2"), t("c", "1")]
    order = Enum.map(Sidebar.order_side(side, nil), & &1.id)
    assert order == ~w(a b c)

    TopicTouch.touch("c", 500)
    # a refresh of the open page does not jump c to the top under Lili's pointer
    assert Enum.map(Sidebar.order_side(side, order), & &1.id) == ~w(a b c)
    assert Enum.map(Sidebar.order_side([t("n", "9") | side], order), & &1.id) == ~w(n a b c)
    # the next page load does
    assert Enum.map(Sidebar.order_side(side, nil), & &1.id) == ~w(c a b)
  end

  test "touches are saved in the store and read back after a restart; junk reads as nothing" do
    TopicTouch.touch("t_saved", 1_000)

    Polianka.TestWait.until(fn ->
      case Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), "topic:touched") do
        {:ok, json} when is_binary(json) -> TopicTouch.decode(json)["t_saved"] == 1_000
        _ -> false
      end
    end)

    TopicTouch.reset()
    assert TopicTouch.all()["t_saved"] == 1_000
    assert TopicTouch.decode("nope") == %{}
    assert TopicTouch.decode(~s({"a":"x","b":3})) == %{"b" => 3}
  end

  test "answering a card touches its topic, whatever the answer's outcome" do
    _ = PoliankaWeb.Actions.answer_ask("a_missing", "start", topic: "t_answered")
    assert is_integer(TopicTouch.all()["t_answered"])
  end
end
