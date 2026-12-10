defmodule PoliankaWeb.SidebarLiveTest do
  @moduledoc "The sidebar keeps updating on an open page: fills, machine-served topics, the order hold."
  # the topic touch table and the event store's meta: serial
  use ExUnit.Case, async: false
  alias PoliankaWeb.Sidebar
  alias PoliankaWeb.Sidebar.{Events, Fill}
  alias PoliankaWeb.TopicTouch

  setup_all do
    PoliankaWeb.Fixtures.start_core()
    :ok
  end

  setup do
    Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), "topic:touched", "{}")
    TopicTouch.reset()
    :ok
  end

  defp socket(assigns \\ %{}),
    do: %Phoenix.LiveView.Socket{transport_pid: self(), assigns: Map.merge(%{__changed__: %{}}, assigns)}

  defp t(id, newest), do: %{id: id, key: "t:" <> id, newest: newest}
  defp ids(s), do: Enum.map(s.assigns.side, & &1.id)

  test "a finished fill is announced to every sidebar page, not only the one that started it" do
    Phoenix.PubSub.subscribe(Polianka.PubSub, Fill.topic())
    t = :ets.new(:sidebar_live_fill, [:set, :public])
    :ets.insert(t, {:side, System.monotonic_time(:millisecond) - 120_000, :val})
    me = self()
    Fill.refresh(socket(), t, 1_000, fn -> :ets.insert(t, {:side, 0, :val}) end, & &1)
    assert_receive :side_reload, 1_000
    assert_receive {:side_filled, ^me}, 1_000
    # the page that started it already reloads: its own announcement is a no-op
    s = socket()
    assert Sidebar.side_refresh({:side_filled, me}, s) == {:halt, s}
  end

  test "a change in a machine-served topic reloads the sidebar within the coalescing window" do
    {:halt, s} = Sidebar.side_refresh({:machine_hint, "t_m"}, socket())
    assert s.assigns.side_reload_pending
    # more changes in the same window add no reload
    {:halt, s2} = Sidebar.side_refresh({:machine_hint, "t_m"}, s)
    assert s2.assigns.side_reload_pending
    assert_receive :side_reload, 1_500
    refute_receive :side_reload, 300
  end

  test "the topic order follows Lili's touches live, but holds while her pointer is in the sidebar" do
    side = [t("a", "3"), t("b", "2"), t("c", "1")]
    s = Sidebar.put_side(socket(), side)
    assert ids(s) == ~w(a b c)

    # not held: an update re-sorts
    TopicTouch.touch("c", 500)
    assert ids(Sidebar.put_side(s, side)) == ~w(c a b)

    # held: the rows stay, a new topic goes last
    {:halt, held} = Events.side_hold("side_hold", %{"on" => true}, s)
    held = Sidebar.put_side(held, [t("n", "9") | side])
    assert ids(held) == ~w(a b c n)

    # released: it sorts again at once
    {:halt, freed} = Events.side_hold("side_hold", %{"on" => false}, held)
    assert ids(freed) == ~w(c n a b)

    # junk is not a hold
    assert {:cont, _} = Events.side_hold("side_hold", %{"on" => "yes"}, s)
  end
end
