defmodule PoliankaWeb.SessionCardsAsyncTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.Controls.SessionCards

  defp sock(key) do
    %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, key: key, assumptions: [], intents: [], myself: nil}
    }
  end

  test "a finished load for the current page fills the cards" do
    done = {:ok, {{"n1", "t1", 0}, {[%{"id" => "L1"}], [%{"id" => "i1"}]}}}
    {:noreply, s} = SessionCards.handle_async(:load, done, sock({"n1", "t1", 0}))
    assert [%{"id" => "L1"}] = s.assigns.assumptions
    assert [%{"id" => "i1"}] = s.assigns.intents
  end

  test "a load for a page the reader already left is dropped" do
    done = {:ok, {{"old", "t1", 0}, {[%{"id" => "L1"}], []}}}
    {:noreply, s} = SessionCards.handle_async(:load, done, sock({"n1", "t1", 0}))
    assert s.assigns.assumptions == []
  end

  test "a failed load leaves the cards as they were" do
    {:noreply, s} = SessionCards.handle_async(:load, {:exit, :boom}, sock({"n1", "t1", 0}))
    assert s.assigns.assumptions == []
  end

  test "a dead render reads the tables inline" do
    assigns = %{__changed__: %{}, key: nil, nid: "n1", tid: nil, root: false, assumptions: [], intents: [], myself: nil}
    s = %Phoenix.LiveView.Socket{assigns: assigns}

    assert {:ok, s2} = SessionCards.update(%{nid: "n1", tid: nil, root: false}, s)
    assert s2.assigns.assumptions == []
  end
end
