defmodule Polianka.Records.MessageMigrationTest do
  @moduledoc """
  Lane D1 migration (c13 rules 1, 2, 4): open inbox commands become `message` requests with their original ids and
  order; a rollback rebuilds the old queue as the stored messages minus the delivered ones. Repeats add nothing.
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Message, Store}
  alias Polianka.TopicLink.Inbox

  @k "message"

  setup do
    %{store: start_store(:event_store)}
  end

  defp cmd(text), do: %{"op" => "rpc", "rpc" => %{"type" => "prompt", "message" => text}, "session" => "a"}

  test "backfill: pending inbox commands keep their ids and order, answered ones stay out, twice adds nothing",
       %{store: s} do
    now = System.os_time(:millisecond)
    {:ok, _} = Inbox.enqueue(s, "t1", "c-a", cmd("a"), 600_000, now)
    {:ok, _} = Inbox.enqueue(s, "t1", "c-b", cmd("b"), 600_000, now + 5)
    {:ok, _} = Inbox.enqueue(s, "t1", "c-done", cmd("x"), 600_000, now + 6)
    :ok = Inbox.result(s, "t1", "c-done", "delivered", %{})

    assert {:ok, 2} = Inbox.backfill(s, s, "t1", "hub", now + 10)
    assert {:ok, 0} = Inbox.backfill(s, s, "t1", "hub", now + 10)

    a = Store.get(s, @k, "c-a", "request")
    b = Store.get(s, @k, "c-b", "request")
    assert Store.get(s, @k, "c-done", "request") == nil
    assert a.owner == "node:t1" and a.state == "new" and a.data["sid"] == "a"
    assert a.data["at"] < b.data["at"]
    assert a.deadline_ms > now and Message.command_of(a)["rpc"]["message"] == "a"
  end

  test "rebuild_old: stored minus delivered, original ids, twice adds nothing", %{store: s} do
    {:ok, _} = Message.send(s, "lili", "t1", "m-open", Message.data_of_command(cmd("o")))
    {:ok, _} = Message.send(s, "lili", "t1", "m-done", Message.data_of_command(cmd("d")))
    {:ok, _} = Store.advance(s, "node:t1", @k, "m-done", "done", %{reason: "delivered"})

    assert {:ok, 1} = Inbox.rebuild_old(s, s, "t1")
    assert {:ok, 0} = Inbox.rebuild_old(s, s, "t1")
    assert [%{"id" => "m-open", "cmd" => %{"rpc" => %{"message" => "o"}}}] = Inbox.pending(s, "t1")
  end
end
