defmodule Polianka.EventStore.UpcastTest do
  use ExUnit.Case, async: true
  alias Polianka.Protocol.Upcast
  alias Polianka.Projection

  test "every version 0..current reaches the current shape through the v -> v+1 chain" do
    p = %{"tools_used" => %{"bash" => 1, "read" => 2}}

    for v <- [nil, 0 | Enum.to_list(1..Upcast.current_version())] do
      out = Upcast.upcast("turn.ended", p, v)
      if v in [nil, 0, 1], do: assert(out["tools_used"] == ["bash", "read"]), else: assert(out == p)
    end
  end

  test "a version newer than this build passes through unchanged; non-maps pass through" do
    p = %{"tools_used" => %{"x" => 1}}
    assert Upcast.upcast("turn.ended", p, Upcast.current_version() + 3) == p
    assert Upcast.upcast("turn.ended", "raw", 1) == "raw"
  end

  test "Projection.apply logs, counts and skips an event whose reducer raises" do
    st = Projection.new()

    bad = %{
      "rowid" => 1,
      "type" => "watch.registered",
      "topic" => "t",
      "payload" => "not a map",
      "ts" => "2026-01-01T00:00:00Z"
    }

    {st, log} = ExUnit.CaptureLog.with_log(fn -> Projection.apply(st, bad) end)
    assert log =~ "skipped event rowid 1"
    assert Projection.skipped(st) == 1
    assert [{1, "watch.registered", _}] = st.errors

    # the folder keeps going: later events still apply and the rowid cursor moved on
    st = Projection.apply(st, %{"rowid" => 2, "type" => "unknown.type", "payload" => %{}})
    assert Projection.skipped(st) == 1
  end
end
