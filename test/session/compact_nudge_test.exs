defmodule Polianka.Session.CompactNudgeTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native.{Turn, Cost}
  alias Polianka.Session.Server

  defp turn(n), do: %{Turn.new() | cost: %{Cost.new() | last: %{input: n, cache_read: 0, cache_write: 0}}}

  test "R15: a settled turn over the limit marks a compaction once; under the limit skips" do
    d = Server.maybe_compact(%{id: "s1", compact_at: 1000}, turn(2000))
    assert d.compact_state["busy"] == true
    assert Server.maybe_compact(d, turn(3000)).compact_state == d.compact_state
    assert Server.maybe_compact(%{id: "s1", compact_at: 1000}, turn(500)).compact_state == %{}
    assert Server.maybe_compact(%{id: "s1", compact_at: 0}, turn(10_000_000)).compact_state == %{}
    assert Server.maybe_compact(%{id: "s1"}, turn(200_000)).compact_state["busy"]
  end
end
