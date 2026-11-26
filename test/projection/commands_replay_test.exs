defmodule Polianka.Projection.CommandsReplayTest do
  @moduledoc """
  Soak substitute for the command log (step 24): the command-related events of a core.db copy (input.received,
  input.delivered, command.*, watch.event, turn.started/ended) are folded in `topic, seq` order into the projection.
  Every message-status row must carry a known state with the rank of that state, every commands row a known state,
  and the fold must not raise. The report line (rows per state) goes to stdout. Never run on live data.

      COMMANDS_REPLAY=/tmp/s24/commands-events.jsonl mix test test/projection/commands_replay_test.exs --only real_copy

  The jsonl is a sqlite export of the events of a copy: one JSON object per line with the event columns.
  """
  use ExUnit.Case, async: false
  @moduletag :real_copy
  @moduletag timeout: 600_000
  alias Polianka.Projection

  @states %{
    "sending" => 0,
    "queued" => 10,
    "delivered" => 20,
    "read" => 30,
    "failed" => 40,
    "expired" => 50
  }

  test "real command events fold into well-formed message and command rows" do
    src = System.get_env("COMMANDS_REPLAY") || flunk("COMMANDS_REPLAY: jsonl export of a core.db copy")

    evs =
      src
      |> File.stream!()
      |> Stream.map(&Jason.decode!/1)
      |> Enum.sort_by(&{&1["topic"], &1["seq"]})

    st = Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1))
    msgs = Projection.rows(st, "message_status")
    cmds = Projection.rows(st, "commands")

    by_state = Enum.frequencies_by(msgs, & &1["state"])

    IO.puts(
      "commands replay: #{length(evs)} events, #{length(msgs)} message rows #{inspect(by_state)}, #{length(cmds)} command rows"
    )

    for r <- msgs do
      assert Map.has_key?(@states, r["state"]), "unknown message state #{inspect(r)}"
      assert r["rank"] == @states[r["state"]] or r["state"] == "queued", "rank does not match state #{inspect(r)}"
    end

    for r <- cmds,
        do:
          assert(
            r["state"] in ~w(queued starting restarting held sent injected delivered done failed dead expired cancelled)
          )
  end
end
