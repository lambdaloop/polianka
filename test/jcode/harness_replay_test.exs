defmodule Polianka.Jcode.HarnessReplayTest do
  @moduledoc """
  Step 19 proof: the v2 delivery path replayed over the input events of a COPY of core.db (never the live file).
  `HARNESS_REPLAY_JSONL` is a JSONL export of the copy's `input.received` / `input.delivered` events. Every command
  runs through the legacy projection (history events) and through the v2 path (jcode frames mapped by `Acks`),
  and the final bubble states must agree. The legacy history matcher is also run over the same sessions: it may
  never conclude something v2 (resend every unacked command with its id) does not do. Differences go to
  `var/parity/harness.jsonl`; the test fails on any.
  """
  use ExUnit.Case, async: true
  alias Polianka.Harness.Jcode.{Acks, Legacy}
  alias Polianka.Projection
  alias Polianka.Projection.{Db, MessageStatus}

  @jsonl System.get_env("HARNESS_REPLAY_JSONL")
  @moduletag skip: is_nil(@jsonl) && "HARNESS_REPLAY_JSONL not set"

  defp events, do: @jsonl |> File.stream!() |> Enum.map(&JSON.decode!/1)

  defp state_of(st, id), do: (Db.get(st, MessageStatus.table(), id) || %{})["state"]

  test "v2 projection and recovery agree with the legacy history on a core.db copy" do
    evs = events()
    received = for %{"type" => "input.received", "payload" => %{"cmd_id" => c}} = e <- evs, is_binary(c), do: {c, e}
    delivered = MapSet.new(for %{"type" => "input.delivered", "payload" => %{"cmd_id" => c}} <- evs, do: c)

    legacy =
      Enum.reduce(evs, Projection.new(), fn
        %{"type" => "input.received"} = e, st -> MessageStatus.input_received(st, e)
        %{"type" => "input.delivered"} = e, st -> MessageStatus.input_delivered(st, e)
      end)

    d = %{id: "replay", jsid: "J", harness_branch: :v2}

    v2 =
      Enum.reduce(received, Projection.new(), fn {c, e}, st ->
        node = e["payload"]["node"]
        frames =
          [%{"ev" => "message_accepted", "client_msg_id" => c, "disposition" => "turn"}] ++
            if(MapSet.member?(delivered, c), do: [%{"ev" => "message_injected", "client_msg_id" => c, "turn_id" => "t"}, %{"ev" => "message_accepted", "client_msg_id" => c, "duplicate" => true}], else: [])

        Enum.reduce(frames, st, fn f, acc ->
          case Acks.result(%{d | id: node}, f) do
            nil -> acc
            r -> MessageStatus.command_result(acc, %{"ts" => e["ts"], "topic" => e["topic"], "payload" => r})
          end
        end)
      end)

    # a prompt the legacy projection never marked delivered (kind "prompt" is ignored by input_received)
    mismatches =
      for {c, _} <- received,
          want = if(MapSet.member?(delivered, c), do: "delivered", else: "queued"),
          got = state_of(v2, c),
          got != want or (MapSet.member?(delivered, c) and state_of(legacy, c) != "delivered"),
          do: %{"cmd_id" => c, "legacy" => state_of(legacy, c), "v2" => got, "want" => want}

    # recovery: per session, the unacked commands against a history holding the delivered ones
    by_node = Enum.group_by(received, fn {_, e} -> e["payload"]["node"] end)

    recovery =
      for {node, cmds} <- by_node do
        text = fn {c, e} -> %{"text" => e["payload"]["text_excerpt"] || "", "cmd_id" => c} end
        {done, open} = Enum.split_with(cmds, fn {c, _} -> MapSet.member?(delivered, c) end)
        history = for x <- done, do: %{"role" => "user", "content" => text.(x)["text"]}
        inflight = Enum.map(open, text)
        legacy_missing = Legacy.missing_inputs(inflight, history)
        %{"node" => node, "open" => length(open), "legacy_would_skip" => length(inflight) - length(legacy_missing),
          "legacy_resend_not_in_v2" => Enum.reject(legacy_missing, &(&1 in inflight)) |> length()}
      end

    bad_recovery = Enum.filter(recovery, &(&1["legacy_resend_not_in_v2"] > 0))

    # a crash between accepted and injected: the resend is a duplicate and never a second delivered row
    dup = %{"ev" => "message_accepted", "client_msg_id" => "x", "duplicate" => true}
    assert Acks.result(d, dup) == nil

    summary = %{"step" => 19, "replay" => "core.db copy", "commands" => length(received), "delivered_in_history" => MapSet.size(delivered),
                "sessions" => map_size(by_node), "mismatches" => length(mismatches), "recovery_mismatches" => length(bad_recovery),
                "legacy_would_skip" => recovery |> Enum.map(& &1["legacy_would_skip"]) |> Enum.sum(), "sample" => Enum.take(mismatches, 5)}

    File.mkdir_p!("var/parity")
    File.write!("var/parity/harness.jsonl", JSON.encode!(summary) <> "\n", [:append])
    assert mismatches == [], inspect(Enum.take(mismatches, 5))
    assert bad_recovery == []
  end
end
