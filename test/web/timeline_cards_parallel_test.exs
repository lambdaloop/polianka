defmodule PoliankaWeb.TimelineCardsParallelTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.PageCache
  alias PoliankaWeb.Read.Timeline
  alias PoliankaWeb.SessionLive
  alias PoliankaWeb.SessionLive.Transcript

  @tables ~w(sessions grants posts results attachments asks)

  defp sock(nid, extra \\ %{}) do
    assigns = Map.merge(%{__changed__: %{}, nid: nid, cards: [], card_lo: :unloaded}, extra)
    %Phoenix.LiveView.Socket{assigns: assigns, transport_pid: self()}
  end

  # a read that reports which tables it was asked for and answers with no rows
  defp spy_read(test) do
    fn
      :table, [_tid, table | _] ->
        send(test, {:read, table})
        {:ok, []}

      _, _ ->
        {:ok, []}
    end
  end

  test "the manager cards read every card table, and a child page does not read the asks" do
    assert Timeline.cards("n1", "t1", true, spy_read(self())) == []

    got =
      for _ <- 1..length(@tables),
          do:
            (receive do
               {:read, t} -> t
             after
               1_000 -> nil
             end)

    assert Enum.sort(got) == Enum.sort(@tables)

    assert Timeline.cards("n2", "t1", false, spy_read(self())) == []

    got =
      for _ <- 1..5,
          do:
            (receive do
               {:read, t} -> t
             after
               1_000 -> nil
             end)

    refute "asks" in got
    refute_receive {:read, "asks"}, 50
  end

  test "the content cache keeps a value while its hash is the same and rebuilds on a new hash" do
    key = {:items, "n-#{System.unique_integer([:positive])}"}
    me = self()
    build = fn v -> fn -> send(me, {:built, v}) && v end end

    assert PageCache.content(key, 1, build.(:a)) == :a
    assert PageCache.content(key, 1, build.(:b)) == :a
    assert PageCache.content(key, 2, build.(:b)) == :b
    assert_received {:built, :a}
    assert_received {:built, :b}
    refute_received {:built, _}
  end

  test "a cards build for the session we left is dropped, the current one is applied and clears the busy flag" do
    s = sock("n2", %{cards_busy: "n2", cards_again: false})
    assert {:noreply, ^s} = SessionLive.handle_async({:cards, "n1"}, {:ok, {:error, []}}, s)

    assert {:noreply, s2} = SessionLive.handle_async({:cards, "n2"}, {:ok, {:error, []}}, s)
    assert s2.assigns.cards_busy == nil
    assert s2.assigns.cards == []
  end

  test "a failed cards build clears the busy flag and a request that came meanwhile is remembered" do
    s = sock("n2", %{cards_busy: "n2", cards_again: false})
    assert {:noreply, s2} = SessionLive.handle_async({:cards, "n2"}, {:exit, :boom}, s)
    assert s2.assigns.cards_busy == nil

    asked = Transcript.load_asks(s)
    assert asked.assigns.cards_again == true
    assert asked.assigns.cards_busy == "n2"
  end
end
