defmodule Polianka.Projection.MessageStatusTest do
  use ExUnit.Case, async: true
  alias Polianka.{Bubble, Projection}

  defp ev(type, p, ts \\ "2026-11-25T00:00:00Z"),
    do: %{
      "id" => "e-#{:erlang.unique_integer([:positive])}",
      "topic" => "t",
      "seq" => 1,
      "type" => type,
      "class" => "control",
      "origin" => "core",
      "ts" => ts,
      "payload" => p
    }

  defp fold(evs), do: Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1))
  defp row(st), do: Projection.rows(st, "message_status") |> hd()

  defp created, do: ev("command.created", %{"cmd_id" => "c1", "op" => "rpc", "target" => "s1"}, "2026-11-25T00:00:01Z")

  defp queued,
    do: ev("command.result", %{"cmd_id" => "c1", "state" => "queued", "node" => "s1"}, "2026-11-25T00:00:02Z")

  defp restarting,
    do: ev("command.result", %{"cmd_id" => "c1", "state" => "restarting", "node" => "s1"}, "2026-11-25T00:00:03Z")

  defp delivered,
    do: ev("input.delivered", %{"node" => "s1", "cmd_id" => "c1", "how" => "steer"}, "2026-11-25T00:00:04Z")

  defp user, do: ev("input.delivered", %{"node" => "s1", "cmd_id" => "c1", "how" => "injected"}, "2026-11-25T00:00:04Z")

  defp received,
    do:
      ev("input.received", %{"node" => "s1", "cmd" => "c1", "kind" => "prompt", "text" => "hi"}, "2026-11-25T00:00:01Z")

  defp how(h), do: ev("input.delivered", %{"node" => "s1", "cmd" => "c1", "how" => h}, "2026-11-25T00:00:02Z")
  defp read, do: ev("turn.started", %{"node" => "s1", "cmd_id" => "c1"}, "2026-11-25T00:00:05Z")

  test "in-order lifecycle: sending, queued, delivered, read" do
    assert row(fold([created()]))["state"] == "sending"
    assert row(fold([created(), queued()]))["state"] == "queued"
    assert row(fold([created(), queued(), delivered()]))["state"] == "delivered"
    r = row(fold([created(), queued(), delivered(), read()]))

    assert %{
             "state" => "read",
             "session" => "s1",
             "since" => "2026-11-25T00:00:01Z",
             "read_at" => "2026-11-25T00:00:05Z"
           } = r
  end

  test "failed, dead and expired are terminal" do
    f = ev("command.result", %{"cmd_id" => "c1", "state" => "failed", "reason" => "gave up after 5 tries"})
    r = row(fold([created(), read(), f]))
    assert %{"state" => "failed", "reason" => "gave up after 5 tries"} = r
    assert row(fold([created(), f, ev("command.expired", %{"cmd_id" => "c1"})]))["state"] == "expired"

    assert row(fold([created(), ev("input.delivered", %{"cmd_id" => "c1", "how" => "failed", "reason" => "x"})]))[
             "state"
           ] == "failed"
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

  test "injected user row before the queued mark keeps delivered; events without a command id are ignored" do
    assert row(fold([created(), user(), queued()]))["state"] == "delivered"
    st = fold([ev("input.received", %{"node" => "s1", "kind" => "system"}), ev("turn.started", %{"node" => "s1"})])
    assert Projection.rows(st, "message_status") == []
  end

  test "the edge's input.received (key cmd, kind prompt) opens the row but proves no delivery; input.delivered how decides" do
    assert Bubble.status(row(fold([received()])), ~U[2026-11-25 00:01:00Z]) == :sending

    hows = [
      {"held", :queued},
      {"queued", :queued},
      {"starting", :starting},
      {"restarting", :restarting},
      {"prompt", :delivered},
      {"follow_up", :delivered},
      {"steer", :delivered},
      {"no_reply", :delivered},
      {"sent", :delivered},
      {"failed", :failed}
    ]

    for {h, want} <- hows do
      for evs <- [[received(), how(h)], [how(h), received()]],
          do: assert(Bubble.status(row(fold(evs)), ~U[2026-11-25 00:01:00Z]) == want, h)
    end

    assert Bubble.status(row(fold([received(), user(), how("held")])), ~U[2026-11-25 00:01:00Z]) == :delivered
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

  test "turn.started reads the message whether or not it opened a turn; a v2 ack with a turn id is read" do
    steer =
      ev(
        "turn.started",
        %{"node" => "s1", "cmd_id" => "c1", "input_id" => "c1", "new_turn" => false},
        "2026-11-25T00:00:06Z"
      )

    assert row(fold([created(), delivered(), steer]))["state"] == "read"
    # a steer is no new turn: the turn marker of the session stays where the last real turn started
    node = &Map.put(&1, "node", "s1")

    start =
      ev("turn.started", %{"node" => "s1", "cmd_id" => "c0", "new_turn" => true}, "2026-11-25T00:00:03Z") |> node.()

    quiet = ev("turn.ended", %{"node" => "s1", "quiet" => true, "duration_s" => 1}, "2026-11-25T00:00:10Z") |> node.()
    st = fold([start, node.(steer), quiet])
    assert [%{"started_at" => started}] = Projection.rows(st, "quiet_turns")
    assert started =~ "00:00:03"

    taken =
      ev(
        "command.result",
        %{"cmd_id" => "c1", "state" => "delivered", "turn_id" => "turn-9", "node" => "s1"},
        "2026-11-25T00:00:07Z"
      )

    assert row(fold([created(), taken]))["state"] == "read"

    assert row(fold([created(), ev("command.result", %{"cmd_id" => "c1", "state" => "delivered", "node" => "s1"})]))[
             "state"
           ] == "delivered"
  end

  test "reload equivalence: events read back from the store (JSON) fold to the same rows" do
    evs = [created(), queued(), restarting(), delivered(), read()]
    reloaded = evs |> Jason.encode!() |> Jason.decode!()
    assert Projection.rows(fold(reloaded), "message_status") == Projection.rows(fold(evs), "message_status")
    assert Projection.dump(fold(reloaded))["message_status"] == Projection.dump(fold(evs))["message_status"]
  end

  test "backfill seeds rows for pre-06 hub commands, leaves existing rows, replay still moves forward" do
    cmds = %{
      "old1" => %{"status" => "ok", "node" => "s1", "ts" => "2026-01-01T00:00:00Z"},
      "old2" => %{"status" => "failed", "reason" => "x"},
      "open" => %{"status" => "pending"}
    }

    st = Polianka.Projection.MessageStatus.backfill(Projection.new(), cmds)
    by = Map.new(Projection.rows(st, "message_status"), &{&1["cmd_id"], &1})
    assert by["old1"]["state"] == "delivered" and by["old2"]["state"] == "failed" and by["open"] == nil
    assert Bubble.status(by["old1"]) == :delivered
    st = Projection.apply(st, ev("turn.started", %{"node" => "s1", "cmd_id" => "old1"}))
    assert Bubble.status(Projection.rows(st, "message_status") |> Enum.find(&(&1["cmd_id"] == "old1"))) == :read
  end

  test "eight scenarios map to the bubble (reducer rows)" do
    scenarios = [
      {[created()], :sending},
      {[created(), queued()], :queued},
      {[created(), queued(), restarting()], :restarting},
      {[created(), delivered()], :delivered},
      {[created(), delivered(), read()], :read},
      {[created(), ev("command.result", %{"cmd_id" => "c1", "state" => "failed"})], :failed},
      {[created(), ev("command.result", %{"cmd_id" => "c1", "state" => "expired", "reason" => "not_resent"})],
       :expired},
      {[created(), ev("command.expired", %{"cmd_id" => "c1"})], :expired},
      {[user(), created()], :delivered}
    ]

    for {evs, want} <- scenarios do
      st = fold(evs)
      assert Bubble.status(row(st), ~U[2026-11-25 00:01:00Z]) == want
      assert Bubble.status(row(fold(Enum.reverse(evs))), ~U[2026-11-25 00:01:00Z]) == want
    end
  end
end
