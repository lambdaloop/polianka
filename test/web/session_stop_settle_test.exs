defmodule PoliankaWeb.SessionLive.ComposerStopSettleTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.SessionLive.Composer

  defp socket(stop_nid), do: %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, stop_nid: stop_nid}}

  test "a node that is no longer working ends the Stopping state" do
    s = Composer.stop_settle(socket("n1"), %{"id" => "n1", "status" => "idle"})
    assert s.assigns.stop_nid == nil
  end

  test "a node still working keeps the Stopping state until the turn ends" do
    s = Composer.stop_settle(socket("n1"), %{"id" => "n1", "status" => "working"})
    assert s.assigns.stop_nid == "n1"
  end

  test "without a Stop in progress the socket is unchanged" do
    s = socket(nil)
    assert Composer.stop_settle(s, %{"id" => "n1", "status" => "idle"}) == s
  end
end
