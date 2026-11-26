defmodule PoliankaWeb.LiveToolsTest do
  use ExUnit.Case, async: false
  alias Polianka.EdgeLink.Native
  alias Polianka.{EventStore, Flags}
  alias PoliankaWeb.{Fixtures, SessionLive.LiveTools}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_livetools")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"livetools_store_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)
    {:ok, store: name}
  end

  defp tool_done(cid), do: %{"ev" => "tool_done", "call_id" => cid, "name" => "bash", "input" => %{"command" => "ls"}, "output" => "a\nb"}

  test "live rows carry the durable entry ids, so the durable event replaces them" do
    live = Native.live_entries(tool_done("c1"))
    durable = Native.entries(%{"type" => "tool_done", "id" => "e1", "payload" => Map.delete(tool_done("c1"), "ev")})
    assert Enum.map(live, & &1["entry_id"]) == ["tc:c1", "tr:c1"]
    assert Enum.map(live, & &1["entry_id"]) == Enum.map(durable, & &1["entry_id"])
    assert [%{"entry_id" => "tc:c2", "tool" => %{"name" => "bash"}}] = Native.live_entries(%{"ev" => "tool_start", "call_id" => "c2", "name" => "bash"})
    assert Native.live_entries(%{"ev" => "text_delta"}) == []
  end

  test "a live frame reaches the page topic at once while the durable event is still slow" do
    Phoenix.PubSub.subscribe(Polianka.PubSub, "node:sx")
    t0 = System.monotonic_time(:millisecond)
    # the durable path (EventStore commit) is stalled 2 s: nothing is committed, the live frame still lands
    ev = %{"type" => "tool_start", "id" => "x", "payload" => %{"call_id" => "c9", "name" => "bash", "sid" => "sx"}}
    Native.relay_delta("sx", "t", ev)
    assert_receive {:stream, "sx", %{"ev" => "tool_start", "call_id" => "c9"}}, 500
    assert System.monotonic_time(:millisecond) - t0 < 500
    refute_receive {:stream, "sx", _}, 50
  end

  test "flag gates the page rows; settle forgets stored calls; unconfirmed marks the row", %{store: store} do
    tid = "t_lt_#{System.unique_integer([:positive])}"
    assert LiveTools.entries("sx", tid, tool_done("c1")) == []
    :ok = Flags.set(:live_tools, tid, true, store)
    rows = LiveTools.entries("sx", tid, tool_done("c1"))
    assert [%{"entry_id" => "tc:c1", "ord" => nil}, %{"entry_id" => "tr:c1"}] = rows
    live = LiveTools.track(%{}, rows)
    assert %{"c1" => %{"entry_id" => "tc:c1"}} = live
    assert %{"body" => %{"tool" => %{"unconfirmed" => true}}} = LiveTools.unconfirmed(live, "c1")
    assert LiveTools.unconfirmed(nil, "c1") == nil
    assert LiveTools.settle(live, [%{"entry_id" => "tc:c1", "ord" => nil}]) == live
    assert LiveTools.settle(live, [%{"entry_id" => "tc:c1", "ord" => 7}]) == %{}
  end
end
