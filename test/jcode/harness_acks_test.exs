defmodule Polianka.Jcode.HarnessAcksTest do
  use ExUnit.Case, async: true
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Projection

  @v2 %{id: "s1", jsid: "J", harness_branch: :v2}
  @old %{id: "s1", jsid: "J"}

  test "request carries the command id as client_msg_id on v2 only" do
    assert Acks.tag(%{req: "send_message"}, %{"cmd_id" => "c1"}, @v2) == %{req: "send_message", client_msg_id: "c1"}
    assert Acks.tag(%{req: "send_message"}, %{"cmd_id" => "c1"}, @old) == %{req: "send_message"}
    assert Acks.tag(%{req: "x"}, "plain text", @v2) == %{req: "x"}
    assert Acks.tag(%{req: "x"}, %{"text" => "t"}, @v2) == %{req: "x"}
  end

  test "an uninjected steer resent as a message goes out under a fresh wire id and its acks read as the command's" do
    m = Acks.resend(@v2, %{"cmd_id" => "c1", "text" => "t"})
    assert %{req: "send_message", client_msg_id: "c1~1"} = Acks.tag(%{req: "send_message"}, m, @v2)
    assert %{req: "send_message", client_msg_id: "c1~2"} = Acks.tag(%{req: "send_message"}, Acks.resend(@v2, m), @v2)
    assert Acks.resend(@old, %{"cmd_id" => "c1"}) == %{"cmd_id" => "c1"}

    assert %{"cmd_id" => "c1", "state" => "delivered"} =
             Acks.result(@v2, %{"ev" => "message_injected", "client_msg_id" => "c1~1"})

    d = Map.put(@v2, :inflight, [m, %{"cmd_id" => "c2"}])
    assert [%{"cmd_id" => "c2"}] = Acks.settle(d, %{"ev" => "message_injected", "client_msg_id" => "c1~1"}).inflight
  end

  test "a session_closed discard requeues the input under a fresh wire id: the daemon keeps accepted ids" do
    d = Map.merge(@v2, %{inflight: [%{"cmd_id" => "c1", "text" => "t"}], follow_ups: :queue.new()})
    acc = Acks.settle(d, %{"ev" => "message_accepted", "client_msg_id" => "c1", "disposition" => "follow_up"})
    assert [%{"accepted" => _}] = acc.inflight

    closed = Acks.settle(acc, %{"ev" => "message_discarded", "client_msg_id" => "c1", "reason" => "session_closed"})
    assert closed.inflight == []
    assert [%{"cmd_id" => "c1", "resend" => 1} = m] = :queue.to_list(closed.follow_ups)
    refute Map.has_key?(m, "accepted")
    assert %{client_msg_id: "c1~1"} = Acks.tag(%{req: "send_message"}, m, @v2)

    # a second closed session: c1~2
    again =
      Acks.settle(%{closed | inflight: [m], follow_ups: :queue.new()}, %{
        "ev" => "message_discarded",
        "client_msg_id" => "c1~1",
        "reason" => "session_closed"
      })

    assert [%{"resend" => 2}] = :queue.to_list(again.follow_ups)
  end

  test "a duplicate accepted answer marks an unmarked input as accepted, so a later session_closed still requeues it" do
    d = Map.merge(@v2, %{inflight: [%{"cmd_id" => "c1", "text" => "t"}], follow_ups: :queue.new()})

    dup =
      Acks.settle(d, %{
        "ev" => "message_accepted",
        "client_msg_id" => "c1",
        "disposition" => "turn",
        "duplicate" => true
      })

    assert [%{"cmd_id" => "c1", "accepted" => _, "accepted_at" => at}] = dup.inflight
    assert is_integer(at)

    closed = Acks.settle(dup, %{"ev" => "message_discarded", "client_msg_id" => "c1", "reason" => "session_closed"})
    assert [%{"cmd_id" => "c1", "resend" => 1}] = :queue.to_list(closed.follow_ups)

    # an entry marked before keeps its first mark (and so its age)
    old = %{d | inflight: [%{"cmd_id" => "c1", "accepted" => 0, "accepted_at" => 5}]}
    kept = Acks.settle(old, %{"ev" => "message_accepted", "client_msg_id" => "c1", "duplicate" => true})
    assert [%{"accepted" => 0, "accepted_at" => 5}] = kept.inflight
  end

  test "frames map to command.result states" do
    acc = Acks.result(@v2, %{"ev" => "message_accepted", "client_msg_id" => "c1", "disposition" => "steer"})

    assert %{"ev" => "command.result", "cmd_id" => "c1", "state" => "accepted", "reason" => "steer", "node" => "s1"} =
             acc

    assert %{"state" => "delivered", "turn_id" => "t1"} =
             Acks.result(@v2, %{"ev" => "message_injected", "client_msg_id" => "c1", "turn_id" => "t1"})

    assert %{"state" => "failed", "reason" => "session_closed", "retryable" => true} =
             Acks.result(@v2, %{"ev" => "message_discarded", "client_msg_id" => "c1", "reason" => "session_closed"})

    assert %{"retryable" => false} =
             Acks.result(@v2, %{"ev" => "message_discarded", "client_msg_id" => "c1", "reason" => "cancelled"})

    assert %{"ev" => "command.result", "cmd_id" => "c1", "state" => "expired", "reason" => "not_resent", "node" => "s1"} =
             Acks.expired(@v2, "c1")
  end

  test "duplicate accepted, no id and legacy branch give nothing" do
    assert Acks.result(@v2, %{"ev" => "message_accepted", "client_msg_id" => "c1", "duplicate" => true}) == nil
    assert Acks.result(@v2, %{"ev" => "message_accepted"}) == nil
    assert Acks.result(@old, %{"ev" => "message_injected", "client_msg_id" => "c1"}) == nil
  end

  test "a wake jcode woke for itself is queued once when never injected, and ignored when injected or still queued" do
    fb = %{"ev" => "wake_fallback", "session_id" => "J", "wake_id" => "w1"}
    m = %{"cmd_id" => "wake:w1", "text" => "n", "accepted" => true}
    sent = Map.merge(@v2, %{inflight: [m], follow_ups: :queue.new()})

    {d, :requeued} = Acks.wake_fallback(sent, fb)
    assert d.inflight == []
    assert :queue.to_list(d.follow_ups) == [%{"cmd_id" => "wake:w1", "text" => "n"}]

    # the requeued wake is already waiting for its turn: a second fallback adds nothing
    assert {^d, :ignored} = Acks.wake_fallback(d, fb)

    # injected (settled out of inflight): ignored
    injected = Map.merge(@v2, %{inflight: [], follow_ups: :queue.new()})
    assert {^injected, :ignored} = Acks.wake_fallback(injected, fb)

    # still queued and not yet sent: left alone, not duplicated
    queued = Map.merge(@v2, %{inflight: [], follow_ups: :queue.from_list([%{"cmd_id" => "wake:w1", "text" => "n"}])})
    assert {^queued, :ignored} = Acks.wake_fallback(queued, fb)

    # a legacy session has no wake acks: nothing is requeued
    legacy = Map.merge(@old, %{inflight: [m], follow_ups: :queue.new()})
    assert {^legacy, :ignored} = Acks.wake_fallback(legacy, fb)

    assert %{"ev" => "wake.fallback", "wake_id" => "w1", "outcome" => "requeued"} =
             Acks.fallback_event(d, fb, :requeued)
  end

  test "wake_ack is sent when the wake's own message (client_msg_id wake:<id>) was injected or is a duplicate" do
    inj = %{"ev" => "message_injected", "client_msg_id" => "wake:w1"}
    assert Acks.wake_frame(@v2, inj) == %{req: "wake_ack", session_id: "J", wake_id: "w1"}

    assert Acks.wake_frame(@v2, %{"ev" => "message_accepted", "client_msg_id" => "wake:w1", "duplicate" => true})
           |> is_map()

    assert Acks.wake_frame(@v2, %{"ev" => "message_injected", "client_msg_id" => "c1"}) == nil
    assert Acks.wake_frame(@old, inj) == nil
  end

  test "a wake resent from a cancelled steer (client_msg_id wake:<id>~1) still acks the wake <id>" do
    inj = %{"ev" => "message_injected", "client_msg_id" => "wake:w1~1"}
    assert Acks.wake_frame(@v2, inj) == %{req: "wake_ack", session_id: "J", wake_id: "w1"}

    dup = %{"ev" => "message_accepted", "client_msg_id" => "wake:w1~2", "duplicate" => true}
    assert Acks.wake_frame(@v2, dup) == %{req: "wake_ack", session_id: "J", wake_id: "w1"}
  end

  test "injected is terminal: accepted in any order never moves the bubble back from delivered" do
    cr = fn s, r, ts ->
      %{
        "id" => "e#{ts}",
        "topic" => "t",
        "seq" => 1,
        "type" => "command.result",
        "class" => "control",
        "origin" => "edge",
        "ts" => "2026-11-25T00:00:0#{ts}Z",
        "payload" => %{"cmd_id" => "c1", "state" => s, "reason" => r, "node" => "s1"}
      }
    end

    fold = fn evs -> Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1)) end
    acc = cr.("accepted", "steer", 1)
    del = cr.("delivered", nil, 2)
    assert [%{"state" => "queued", "reason" => "steer"}] = Projection.rows(fold.([acc]), "message_status")

    for evs <- [[acc, del], [del, acc], [acc, del, acc]],
        do: assert([%{"state" => "delivered"}] = Projection.rows(fold.(evs), "message_status"))

    fail = cr.("failed", "session_closed", 3)

    assert [%{"state" => "failed", "reason" => "session_closed"}] =
             Projection.rows(fold.([acc, fail]), "message_status")
  end
end
