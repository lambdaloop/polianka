defmodule Polianka.TopicLink.InboxTest do
  # architecture B4 (W4, W6): the hub's durable inbox for a node-owned topic
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.TopicLink.Inbox

  @moduletag :tmp_dir
  @t0 1_000_000

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"inbox_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "hub.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: name
    )

    {:ok, store: name}
  end

  test "commands come back in the order they were queued, once each", %{store: s} do
    assert {:ok, "pending"} = Inbox.enqueue(s, "i1", "c-a", %{"op" => "a"}, 60_000, @t0)
    assert {:ok, "pending"} = Inbox.enqueue(s, "i1", "c-b", %{"op" => "b"}, 60_000, @t0 + 5)
    assert {:ok, "pending"} = Inbox.enqueue(s, "i1", "c-a", %{"op" => "again"}, 60_000, @t0 + 9)
    assert Enum.map(Inbox.pending(s, "i1", @t0 + 10), & &1["id"]) == ["c-a", "c-b"]
    assert %{"cmd" => %{"op" => "a"}} = Inbox.status(s, "i1", "c-a", @t0 + 10)
  end

  test "an answered command leaves the pending list and the first answer stands", %{store: s} do
    {:ok, _} = Inbox.enqueue(s, "i1", "c-a", %{}, 60_000, @t0)
    assert :ok = Inbox.result(s, "i1", "c-a", "delivered", %{"ok" => true})
    assert :ok = Inbox.result(s, "i1", "c-a", "failed", nil)
    assert Inbox.pending(s, "i1", @t0 + 1) == []
    assert %{"status" => "delivered"} = Inbox.status(s, "i1", "c-a", @t0 + 1)
    assert {:ok, "delivered"} = Inbox.enqueue(s, "i1", "c-a", %{}, 60_000, @t0 + 2)
  end

  test "an overdue command is answered expired and not handed out", %{store: s} do
    {:ok, _} = Inbox.enqueue(s, "i1", "c-a", %{}, 100, @t0)
    assert %{"status" => "expired"} = Inbox.status(s, "i1", "c-a", @t0 + 200)
    assert Inbox.pending(s, "i1", @t0 + 200) == []
    assert %{"status" => "expired"} = Inbox.status(s, "i1", "c-a", @t0 + 200)
  end

  test "W6: frozen time does not count against a deadline", %{store: s} do
    {:ok, _} = Inbox.enqueue(s, "i1", "c-a", %{}, 1_000, @t0)
    :ok = Inbox.pause(s, @t0 + 100)
    # a long freeze: nothing expires while it lasts
    assert [%{"id" => "c-a"}] = Inbox.pending(s, "i1", @t0 + 50_000)
    :ok = Inbox.resume(s, @t0 + 50_100)
    assert [%{"id" => "c-a"}] = Inbox.pending(s, "i1", @t0 + 50_900)
    assert [] = Inbox.pending(s, "i1", @t0 + 51_200)
    assert %{"status" => "expired"} = Inbox.status(s, "i1", "c-a", @t0 + 51_200)
  end

  test "pause twice keeps the first start and resume without pause is a no-op", %{store: s} do
    assert :ok = Inbox.resume(s, @t0)
    :ok = Inbox.pause(s, @t0 + 10)
    :ok = Inbox.pause(s, @t0 + 500)
    :ok = Inbox.resume(s, @t0 + 1_010)
    assert Inbox.clock(s, @t0 + 2_000) == @t0 + 1_000
  end

  test "wall_ms tells the node when a deadline falls on its own clock", %{store: s} do
    {:ok, _} = Inbox.enqueue(s, "i1", "c-a", %{}, 1_000, @t0)
    [%{"expires_at" => at}] = Inbox.pending(s, "i1", @t0)
    assert Inbox.wall_ms(s, at, @t0) == @t0 + 1_000
    :ok = Inbox.pause(s, @t0 + 10)
    :ok = Inbox.resume(s, @t0 + 4_010)
    assert Inbox.wall_ms(s, at, @t0 + 5_000) == @t0 + 5_000
  end

  test "W4: pending commands of the edge log are imported with their ids, once", %{store: s} do
    recs = [
      %{"id" => "old-1", "cmd" => %{"op" => "x"}, "created_ms" => @t0, "expires_at" => @t0 + 60_000},
      %{"id" => "old-2", "cmd" => %{"op" => "y"}, "created_ms" => @t0 + 1, "expires_at" => @t0 + 60_000}
    ]

    assert {:ok, 2} = Inbox.import_pending(s, "i1", recs)
    assert {:ok, 0} = Inbox.import_pending(s, "i1", recs)
    assert Enum.map(Inbox.pending(s, "i1", @t0 + 5), & &1["id"]) == ["old-1", "old-2"]
  end
end
