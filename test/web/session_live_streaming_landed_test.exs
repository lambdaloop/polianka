defmodule PoliankaWeb.SessionLive.StreamingLandedTest do
  # A committed assistant row that arrives through the page cursor must drop the live draft under it
  # (no double message). live_landed/1 is that check: no settle timer, same rule as live_settle/2.
  use ExUnit.Case, async: true

  alias PoliankaWeb.SessionLive.Streaming

  defp sock(assigns) do
    streams = %{__ref__: 0, __changed__: MapSet.new(), __configured__: %{}}
    private = %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}

    %Phoenix.LiveView.Socket{
      private: private,
      assigns: Map.merge(%{__changed__: %{}, nid: "n1", streams: streams}, assigns)
    }
  end

  test "a committed row past the draft start clears an active draft" do
    s = sock(%{live: :on, live_top: 5, top: 7, atop: 7, live_len: 3, live_ms: 0, live_stalled: false, partial: nil})
    s = Streaming.live_landed(s)
    assert s.assigns.live == nil
    assert s.assigns.live_top == nil
  end

  test "a committed row past the draft start clears a finished draft" do
    s = sock(%{live: :done, live_top: 5, top: 7, atop: 7, live_len: 3})
    assert Streaming.live_landed(s).assigns.live == nil
  end

  test "an assistant row not past the draft start keeps the draft" do
    s = sock(%{live: :on, live_top: 5, top: 5, atop: 5, live_len: 3})
    assert Streaming.live_landed(s).assigns.live == :on
  end

  test "no committed assistant row yet keeps the draft" do
    s = sock(%{live: :done, live_top: 5, top: 5, atop: nil, live_len: 3})
    assert Streaming.live_landed(s).assigns.live == :done
  end

  test "no draft means nothing to clear" do
    s = sock(%{live: nil, live_top: nil, top: 7, atop: 7})
    assert Streaming.live_landed(s).assigns.live == nil
  end
end
