defmodule PoliankaWeb.SessionLagTest do
  use ExUnit.Case, async: true
  alias Phoenix.LiveView.Socket
  alias PoliankaWeb.SessionLive.Lag, as: PageLag

  defp socket(assigns \\ %{}) do
    base = %{__changed__: %{}, nid: "n1", lag: nil, lag_refetch_at: nil}
    %Socket{assigns: Map.merge(base, assigns)}
  end

  defp stale(lag_seqs \\ 6, ms \\ 9_000) do
    %{store_head_seq: 10, projected_seq: 4, lag_seqs: lag_seqs, lag_ms: ms, stale: true}
  end

  defp fresh, do: %{store_head_seq: 10, projected_seq: 10, lag_seqs: 0, lag_ms: 0, stale: false}

  test "a stale reading shows how far behind the page is" do
    assert PageLag.hint(stale()) == "Behind by 6 events or 9s"
  end

  test "a fresh or unknown reading shows no hint" do
    assert PageLag.hint(fresh()) == nil
    assert PageLag.hint(nil) == nil
    assert PageLag.hint(%{stale: false, lag_seqs: nil, lag_ms: nil}) == nil
  end

  test "a stale reading refetches the page at once, then at most every 10 s" do
    now = System.os_time(:millisecond)

    assert PageLag.refetch?(stale(), nil, now)
    refute PageLag.refetch?(stale(), now - 1_000, now)
    assert PageLag.refetch?(stale(), now - 11_000, now)
    refute PageLag.refetch?(fresh(), nil, now)
  end

  test "a lag reading for another node is dropped" do
    assert {:halt, s} = PageLag.info({:lag, "other", fresh()}, socket())
    assert s.assigns.lag == nil
  end

  test "a fresh reading for this node is stored without a refetch" do
    assert {:halt, s} = PageLag.info({:lag, "n1", fresh()}, socket())
    assert s.assigns.lag == fresh()
    assert s.assigns.lag_refetch_at == nil
  end

  test "a tick without a bound topic halts and sends nothing" do
    assert {:halt, _s} = PageLag.info(:lag_tick, socket())
    refute_received {:lag, _, _}
  end

  test "other messages pass on to the next hook" do
    assert {:cont, _s} = PageLag.info(:something_else, socket())
  end
end
