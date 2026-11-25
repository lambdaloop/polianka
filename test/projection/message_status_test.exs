defmodule Polianka.Projection.MessageStatusTest do
  use ExUnit.Case, async: true
  alias Polianka.{Bubble, Projection}

  defp ev(type, p, ts \\ "2026-11-25T00:00:00Z"), do: %{"id" => "e-#{:erlang.unique_integer([:positive])}", "topic" => "t", "seq" => 1, "type" => type, "class" => "control", "origin" => "core", "ts" => ts, "payload" => p}
  defp fold(evs), do: Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1))
  defp row(st), do: Projection.rows(st, "message_status") |> hd()

  defp created, do: ev("command.created", %{"cmd_id" => "c1", "op" => "rpc", "target" => "s1"}, "2026-11-25T00:00:01Z")
  defp queued, do: ev("command.result", %{"cmd_id" => "c1", "state" => "queued", "node" => "s1"}, "2026-11-25T00:00:02Z")
  defp restarting, do: ev("command.result", %{"cmd_id" => "c1", "state" => "restarting", "node" => "s1"}, "2026-11-25T00:00:03Z")
  defp delivered, do: ev("input.delivered", %{"node" => "s1", "cmd_id" => "c1", "how" => "steer"}, "2026-11-25T00:00:04Z")
  defp user, do: ev("input.received", %{"node" => "s1", "kind" => "user", "cmd_id" => "c1"}, "2026-11-25T00:00:04Z")
  defp read, do: ev("turn.started", %{"node" => "s1", "cmd_id" => "c1"}, "2026-11-25T00:00:05Z")

  test "in-order lifecycle: sending, queued, delivered, read" do
    assert row(fold([created()]))["state"] == "sending"
    assert row(fold([created(), queued()]))["state"] == "queued"
    assert row(fold([created(), queued(), delivered()]))["state"] == "delivered"
    r = row(fold([created(), queued(), delivered(), read()]))
    assert %{"state" => "read", "session" => "s1", "since" => "2026-11-25T00:00:01Z", "read_at" => "2026-11-25T00:00:05Z"} = r
  end

  test "failed, dead and expired are terminal" do
    f = ev("command.result", %{"cmd_id" => "c1", "state" => "failed", "reason" => "gave up after 5 tries"})
    r = row(fold([created(), read(), f]))
    assert %{"state" => "failed", "reason" => "gave up after 5 tries"} = r
    assert row(fold([created(), f, ev("command.expired", %{"cmd_id" => "c1"})]))["state"] == "expired"
    assert row(fold([created(), ev("input.delivered", %{"cmd_id" => "c1", "how" => "failed", "reason" => "x"})]))["state"] == "failed"
  end

  test "any permutation and duplication gives the in-order result" do
    f = ev("command.result", %{"cmd_id" => "c1", "state" => "failed", "reason" => "boom"})
    sets = [
      [created(), queued(), restarting(), delivered(), user(), read()],
      [created(), queued(), restarting(), f, delivered()],
      [created(), queued(), restarting()]
    ]

    for evs <- sets do
      want = row(fold(evs))

      for _ <- 1..60 do
        shuffled = Enum.shuffle(evs ++ Enum.take_random(evs, 3))
        assert row(fold(shuffled)) == want
      end
    end
  end

  test "injected user row before the queued mark keeps delivered; events of other kinds are ignored" do
    assert row(fold([created(), user(), queued()]))["state"] == "delivered"
    st = fold([ev("input.received", %{"node" => "s1", "kind" => "system"}), ev("turn.started", %{"node" => "s1"})])
    assert Projection.rows(st, "message_status") == []
  end

  test "Bubble maps rows to one state and label; stale sending reads expired" do
    assert Bubble.status(row(fold([created(), queued(), restarting()])), ~U[2026-11-25 01:00:00Z]) == :restarting
    assert Bubble.status(row(fold([created(), queued()]))) == :queued
    assert Bubble.status(row(fold([created()])), ~U[2026-11-25 00:01:00Z]) == :sending
    assert Bubble.status(row(fold([created()])), ~U[2026-11-27 00:00:00Z]) == :expired
    assert Bubble.status(nil) == :sending
    assert Bubble.label(:read) == "read"
    assert Bubble.resend?(:failed) and Bubble.resend?(:expired) and not Bubble.resend?(:queued)
  end

  test "reload equivalence: events read back from the store (JSON) fold to the same rows" do
    evs = [created(), queued(), restarting(), delivered(), read()]
    reloaded = evs |> Jason.encode!() |> Jason.decode!()
    assert Projection.rows(fold(reloaded), "message_status") == Projection.rows(fold(evs), "message_status")
    assert Projection.dump(fold(reloaded))["message_status"] == Projection.dump(fold(evs))["message_status"]
  end

  test "flag is registered and off by default" do
    refute Polianka.Flags.on?("t", :message_status)
  end
end
