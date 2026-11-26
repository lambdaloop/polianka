defmodule Polianka.EventStore.EventUpcastTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Upcast}
  alias Polianka.Protocol.Upcast, as: Payload

  @cur Payload.current_version()

  # a v1 / TS-stack event: no "v", tools_used as a map
  defp v_less, do: %{"type" => "turn.ended", "payload" => %{"tools_used" => %{"read" => 1, "bash" => 2}}}

  test "an event without v reads back as the current shape and names the current version" do
    out = Upcast.upcast(v_less())
    assert out["v"] == @cur
    assert out["payload"]["tools_used"] == ["bash", "read"]
  end

  test "nil and 0 are the same as missing; the current version is left alone" do
    for v <- [nil, 0] do
      out = v_less() |> Map.put("v", v) |> Upcast.upcast()
      assert out["v"] == @cur and out["payload"]["tools_used"] == ["bash", "read"]
    end

    cur = %{"type" => "turn.ended", "v" => @cur, "payload" => %{"tools_used" => ["a"]}}
    assert Upcast.upcast(cur) == cur
  end

  test "an event from a newer build keeps its version and is flagged" do
    ev = %{"type" => "turn.ended", "v" => @cur + 1, "payload" => %{"tools_used" => %{"x" => 1}}}
    out = Upcast.upcast(ev)
    assert out["v"] == @cur + 1 and out["newer_version"] == true
    assert out["payload"] == ev["payload"]
  end

  test "anything that is not an event passes through" do
    assert Upcast.upcast(nil) == nil
    assert Upcast.upcast(%{"payload" => %{}}) == %{"payload" => %{}}
  end

  test "stored v-less rows decode to the current shape, and new events are written with v", %{tmp_dir: dir} do
    row = [
      1,
      "e1",
      "t",
      1,
      nil,
      nil,
      "2026-01-01T00:00:00Z",
      "2026-01-01T00:00:00Z",
      "turn.ended",
      "x",
      nil,
      "hub",
      0,
      ~s({"tools_used":{"z":1,"a":2}}),
      nil
    ]

    ev = Reader.decode(row)
    assert ev["v"] == @cur
    assert ev["payload"]["tools_used"] == ["a", "z"]

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    {:ok, _} = EventStore.append(store, "t1", [%{"type" => "post.created", "payload" => %{}}])
    assert {:ok, [[v]]} = Reader.q(store, "SELECT v FROM events WHERE topic = 't1'", [], 2_000)
    assert v == @cur
    {:ok, [stored]} = Reader.read(store, "t1", 0, 10)
    assert stored["v"] == @cur
  end
end
