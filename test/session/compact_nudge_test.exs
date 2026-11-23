defmodule Polianka.Session.CompactNudgeTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native.{Turn, Cost}
  alias Polianka.Session.Server

  defp turn(n), do: %{Turn.new() | cost: %{Cost.new() | last: %{input: n, cache_read: 0, cache_write: 0}}}
  defp d(extra), do: Map.merge(%{id: "s1", conn: self(), jsid: "j1"}, extra)

  test "R15: a settled turn over the limit marks a compaction once; under the limit skips" do
    d = Server.maybe_compact(d(%{compact_at: 1000}), turn(2000))
    assert d.compact_state["busy"] == true
    assert_received {:"$gen_cast", {:send, %{req: "compact", session_id: "j1"}}}
    assert Server.maybe_compact(d, turn(3000)).compact_state == d.compact_state
    assert Server.maybe_compact(d(%{compact_at: 1000}), turn(500)).compact_state == %{}
    assert Server.maybe_compact(d(%{compact_at: 0}), turn(10_000_000)).compact_state == %{}
    assert Server.maybe_compact(d(%{}), turn(200_000)).compact_state["busy"]
  end

  test "with no conn nothing is sent and the session is not left busy" do
    d = Server.maybe_compact(%{id: "s1", compact_at: 1000}, turn(2000))
    refute Map.get(d, :compact_state)
    refute_received {:"$gen_cast", _}
  end
end
