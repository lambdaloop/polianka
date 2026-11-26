defmodule Polianka.Session.CompactNudgeTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native.{Turn, Cost}
  alias Polianka.Session.Server

  defp turn(n), do: %{Turn.new() | cost: %{Cost.new() | last: %{input: n, cache_read: 0, cache_write: 0}}}
  defp d(extra), do: Map.merge(%{id: "s1", conn: self(), jsid: "j1"}, extra)

  test "the hub never asks a jcode session to compact, however large its context" do
    for n <- [2_000, 200_000, 10_000_000] do
      d0 = d(%{compact_at: 1000})
      assert Server.maybe_compact(d0, turn(n)) == d0
    end

    refute_received {:"$gen_cast", {:send, %{req: "compact"}}}
  end

  test "compaction frames jcode sends on its own are never a failed turn" do
    d = Map.put(d(%{}), :compacting, System.monotonic_time(:millisecond))
    assert Server.compacting?(d)
    {d2, ev} = Server.compaction_frame(d, "error", %{"ev" => "error"})
    assert ev["compaction"] == true
    refute Server.compacting?(d2)

    assert Polianka.EdgeLink.Native.protocol_events(%{
             "type" => "turn_failed",
             "payload" => %{"sid" => "s1", "compaction" => true}
           }) == []
  end
end
