defmodule Polianka.EdgeLink.NativeTurnTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native
  alias Polianka.EdgeLink.Native.{Cost, Turn}
  alias Polianka.Session.Server

  defmodule FakeStore do
    def append(name, topic, evs) do
      send(name, {:appended, topic, evs})
      {:ok, Enum.map(evs, fn _ -> 1 end)}
    end
  end

  defp link(ev), do: Server.link_event(ev)

  test "turn_done without a summary -> turn.ended done (turn state reaches the hub)" do
    [e] = Native.protocol_events(link(%{"ev" => "turn_done", "id" => "j:turn_done:1", "sid" => "s_1"}))

    assert %{
             "type" => "turn.ended",
             "id" => "turn.ended:j:turn_done:1",
             "node" => "s_1",
             "payload" => %{"outcome" => "done", "tools_used" => []}
           } = e

    assert is_binary(e["ts"])
  end

  test "turn_stopped -> aborted, no turn.error" do
    assert [%{"type" => "turn.ended", "payload" => %{"outcome" => "aborted"}}] =
             Native.protocol_events(link(%{"ev" => "turn_stopped", "id" => "j:stop:1", "sid" => "s_1"}))
  end

  test "turn_failed -> turn.ended errored + turn.error with TS classification and takeaway" do
    evs =
      Native.protocol_events(
        link(%{"ev" => "turn_failed", "id" => "j:turn_failed:2", "sid" => "s_1", "reason" => "429 rate limit exceeded"})
      )

    assert [
             %{
               "type" => "turn.ended",
               "payload" => %{
                 "outcome" => "errored",
                 "error" => "429 rate limit exceeded",
                 "error_class" => "rate_limit"
               }
             },
             %{
               "type" => "turn.error",
               "id" => "turn.error:j:turn_failed:2",
               "takeaway" => "turn failed: 429 rate limit exceeded",
               "payload" => %{
                 "error" => "429 rate limit exceeded",
                 "retryable" => true,
                 "error_class" => "rate_limit",
                 "label" => "rate limit",
                 "auto_retrying" => false
               }
             }
           ] = evs
  end

  test "turn_failed with an auto-resume plan: hub-only until notify, auto_resume on turn.ended, transcript error row" do
    plan = %{
      "attempts" => 0,
      "in_s" => 60,
      "notify" => false,
      "auto_retrying" => true,
      "since" => "2026-01-01T00:00:00.000Z",
      "max" => 8
    }

    ev =
      link(%{
        "ev" => "turn_failed",
        "id" => "j:tf:3",
        "sid" => "s_1",
        "reason" => "ECONNRESET",
        "turn" => %{"auto_resume" => plan}
      })

    assert [%{"type" => "turn.ended", "payload" => %{"auto_resume" => %{"attempt" => 1, "in_s" => 60, "max" => 8}}}] =
             Native.protocol_events(ev)

    notify =
      link(%{
        "ev" => "turn_failed",
        "id" => "j:tf:4",
        "sid" => "s_1",
        "reason" => "ECONNRESET",
        "turn" => %{"auto_resume" => %{plan | "notify" => true, "attempts" => 3}}
      })

    assert [
             _,
             %{
               "type" => "turn.error",
               "payload" => %{"auto_retrying" => true, "attempts" => 3, "since" => "2026-01-01T00:00:00.000Z"}
             }
           ] = Native.protocol_events(notify)

    assert [
             %{
               "entry_id" => "err:j:tf:3",
               "kind" => "error",
               "role" => "system",
               "text" => "Turn failed (network): ECONNRESET · auto-retry in 60 s"
             }
           ] = Native.entries(ev)
  end

  test "non-turn events and events without sid -> nothing" do
    assert Native.protocol_events(link(%{"ev" => "text_done", "id" => "x", "sid" => "s_1", "text" => "hi"})) == []
    assert Native.protocol_events(link(%{"ev" => "turn_done", "id" => "x"})) == []
  end

  test "Turn accumulates tools, cost and error; finish summary drives turn.ended, turn.error and cost session.status" do
    t =
      Turn.new(model: "claude-opus-4-8")
      |> Turn.observe(%{"ev" => "message_accepted"}, 1_000)
      |> Turn.observe(%{"ev" => "tool_start", "name" => "bash", "call_id" => "c1"}, 1_100)
      |> Turn.observe(%{"ev" => "tool_done", "name" => "bash", "call_id" => "c1"}, 1_200)
      |> Turn.observe(%{"ev" => "tool_start", "name" => "read", "call_id" => "c2"}, 1_300)
      # 1M input, 100k output on opus-4-8: (5 + 2.5) * 0.1 = 0.75 USD
      |> Turn.observe(%{"ev" => "token_usage", "input" => 1_000_000, "output" => 100_000}, 1_400)
      # jcode's end-of-stream repeat: not counted again
      |> Turn.observe(%{"ev" => "token_usage", "input" => 1_000_000, "output" => 100_000}, 1_500)
      |> Turn.observe(%{"ev" => "text_done", "text" => "all done"}, 1_600)

    {s, t} = Turn.finish(t, %{"ev" => "turn_done"}, 3_500)

    assert %{
             "outcome" => "done",
             "duration_s" => 2.5,
             "tools_used" => ["bash", "read"],
             "cost_delta_usd" => 0.75,
             "tokens" => 1_100_000,
             "cost" => %{"cost_usd" => 0.75, "tokens" => 1_100_000}
           } = s

    refute t.active

    [ended, %{"type" => "session.reported", "payload" => %{"reason" => "done"}}, status] =
      Native.protocol_events(link(%{"ev" => "turn_done", "id" => "j:td:1", "sid" => "s_1", "turn" => s}))

    assert %{
             "type" => "turn.ended",
             "payload" => %{
               "outcome" => "done",
               "cost_delta_usd" => 0.75,
               "tools_used" => ["bash", "read"],
               "last_text_excerpt" => "all done",
               "duration_s" => 2.5
             }
           } = ended

    assert %{
             "type" => "session.status",
             "id" => "session.status:j:td:1",
             "node" => "s_1",
             "payload" => %{"cost_usd" => 0.75}
           } = status

    refute Map.has_key?(status["payload"], "status")

    # second turn: only its own delta; an error frame makes it errored
    t =
      t
      |> Turn.observe(%{"ev" => "user"}, 4_000)
      |> Turn.observe(%{"ev" => "token_usage", "input" => 0, "output" => 100_000}, 4_100)
      |> Turn.observe(%{"ev" => "error", "message" => "overloaded_error"}, 4_200)

    {s2, _} = Turn.finish(t, %{"ev" => "turn_done"}, 5_000)

    assert %{
             "outcome" => "errored",
             "error" => "overloaded_error",
             "cost_delta_usd" => 0.25,
             "tools_used" => [],
             "cost" => %{"cost_usd" => 1.0}
           } = s2

    assert [
             _,
             %{"type" => "turn.error", "payload" => %{"error_class" => "overloaded", "retryable" => true}},
             %{"type" => "session.reported"},
             _
           ] =
             Native.protocol_events(link(%{"ev" => "turn_done", "id" => "j:td:2", "sid" => "s_1", "turn" => s2}))
  end

  test "Cost: growing call counts the difference; unpriced model leaves cost unknown" do
    c =
      Cost.new()
      |> Cost.observe(%{"input" => 1_000_000, "output" => 0}, "openai", "gpt-5")
      |> Cost.observe(%{"input" => 1_000_000, "output" => 1_000_000}, "openai", "gpt-5")

    assert_in_delta c.total, 11.25, 1.0e-9
    u = Cost.observe(Cost.new(), %{"input" => 10, "output" => 5}, nil, "mystery-1")
    assert u.unpriced == %{"unknown/mystery-1" => 15}
    refute Map.has_key?(Cost.stats(u), "cost_usd")
  end

  test "project/4 appends the protocol events for a turn end" do
    Process.register(self(), :native_turn_test_store)

    Native.project(FakeStore, :native_turn_test_store, "t1", [
      link(%{"ev" => "turn_done", "id" => "j:td:9", "sid" => "s_9"})
    ])

    assert_received {:appended, "t1", [%{"type" => "turn.ended", "node" => "s_9"}]}
  end

  test "project/4 keeps the protocol events and other sessions when one transcript write fails" do
    Process.register(self(), :native_turn_test_store)

    # FakeStore has no transcript functions: every Transcript.put raises
    Native.project(FakeStore, :native_turn_test_store, "t1", [
      link(%{"ev" => "text_done", "id" => "j:tx:1", "sid" => "s_1", "text" => "hi"}),
      link(%{"ev" => "turn_done", "id" => "j:td:1", "sid" => "s_1"}),
      link(%{"ev" => "turn_done", "id" => "j:td:2", "sid" => "s_2"})
    ])

    assert_received {:appended, "t1", [%{"type" => "turn.ended", "node" => "s_1"}]}
    assert_received {:appended, "t1", [%{"type" => "turn.ended", "node" => "s_2"}]}
  end

  test "usage since the last text_done goes on the assistant_text entry (cache hit chip)" do
    t =
      Turn.new(model: "claude-opus-4-8")
      |> Turn.observe(
        %{
          "ev" => "token_usage",
          "input" => 100,
          "output" => 10,
          "cache_read_input" => 900,
          "cache_creation_input" => 50
        },
        1
      )
      # stream repeat with more output: only the output grows
      |> Turn.observe(
        %{
          "ev" => "token_usage",
          "input" => 100,
          "output" => 30,
          "cache_read_input" => 900,
          "cache_creation_input" => 50
        },
        2
      )
      |> Turn.observe(
        %{"ev" => "token_usage", "input" => 20, "output" => 5, "cache_read_input" => 1000, "cache_creation_input" => 0},
        3
      )

    {u, t} = Turn.take_usage(t)
    assert %{"input" => 120, "cache_read" => 1900, "cache_write" => 50, "output" => 35, "total_tokens" => 2105} = u
    assert u["cost_usd"] > 0
    assert {nil, _} = Turn.take_usage(t)
    [e] = Native.entries(link(%{"ev" => "text_done", "id" => "j:td:1", "sid" => "s_1", "text" => "hi", "usage" => u}))
    assert e["kind"] == "assistant_text" and e["usage"]["cache_read"] == 1900
  end

  test "mid-turn context usage: first reading, throttle, warning level crossing, session.status" do
    use_at = fn t, tok, ms ->
      Turn.observe(
        t,
        %{"ev" => "token_usage", "input" => tok, "output" => 10, "cache_read_input" => 0, "cache_creation_input" => 0},
        ms
      )
    end

    t = Turn.new(model: "claude-opus-4-8")
    assert Turn.context_due(t, nil, 0) == nil
    t = use_at.(t, 100_000, 1)
    assert {%{"tokens" => 100_000, "context_window" => 1_000_000}, last} = Turn.context_due(t, nil, 1_000)
    # small change or too soon: nothing
    assert Turn.context_due(use_at.(t, 100_500, 2), last, 60_000) == nil
    assert Turn.context_due(use_at.(t, 150_000, 2), last, 5_000) == nil
    assert {%{"tokens" => 150_000}, _} = Turn.context_due(use_at.(t, 150_000, 2), last, 16_000)
    # crossing 80 % publishes at once
    assert {%{"tokens" => 850_000}, {850_000, 1, 2_000}} = Turn.context_due(use_at.(t, 850_000, 2), last, 2_000)

    [st] =
      Native.protocol_events(
        link(%{
          "ev" => "context",
          "id" => "j:context:1",
          "sid" => "s_1",
          "tokens" => 150_000,
          "context_window" => 1_000_000,
          "cost" => %{"cost_usd" => 0.5, "tokens" => 150_010}
        })
      )

    assert %{
             "type" => "session.status",
             "node" => "s_1",
             "id" => "session.status:j:context:1",
             "payload" => %{"context_tokens" => 150_000, "context_window" => 1_000_000, "cost_usd" => 0.5}
           } = st

    refute Map.has_key?(st["payload"], "status")
    # no cost known yet: only the context fields
    [st] =
      Native.protocol_events(
        link(%{"ev" => "context", "id" => "j:context:2", "sid" => "s_1", "tokens" => 5, "cost" => %{}})
      )

    assert st["payload"] == %{"context_tokens" => 5}
  end

  test "a daemon refusing a late tool_result does not fail the running turn" do
    t =
      Turn.new(model: "claude-opus-5-5")
      |> Turn.observe(%{"ev" => "message_accepted"}, 1_000)
      |> Turn.observe(%{"ev" => "error", "reply_to" => nil, "message" => "Unknown or expired SDK tool call"}, 1_100)
      |> Turn.observe(%{"ev" => "error", "message" => "Already processing a message"}, 1_200)

    {s, _} = Turn.finish(t, %{"ev" => "turn_done"}, 2_000)
    assert s["outcome"] == "done"
    refute Map.has_key?(s, "error")
  end

  describe "turn failure reason is never a bare \"error\"" do
    test "error frame message + code reach the turn summary" do
      t = Turn.new() |> Turn.observe(%{"ev" => "user"})
      t = Turn.observe(t, %{"ev" => "error", "message" => "provider overloaded", "code" => "529"})
      {s, _} = Turn.finish(t, %{"ev" => "turn_failed", "reason" => "error"})
      assert s["error"] == "provider overloaded (code 529)"
    end

    test "bare error frame keeps its code or says it had no message" do
      assert Turn.reason_text(%{"ev" => "error", "message" => "error", "code" => "daemon_restarting"}, "error frame") ==
               "jcode error frame daemon_restarting"

      assert Turn.reason_text(%{"ev" => "error", "message" => "error"}, "error frame") =~ "without a message"
      refute Turn.reason_text(%{}, "turn_failed") == "error"
    end

    test "turn_failed reason \"error\" with no summary: turn.error says more than error" do
      evs =
        Native.protocol_events(link(%{"ev" => "turn_failed", "id" => "j:tf:9", "sid" => "s_1", "reason" => "error"}))

      [%{"payload" => %{"error" => e1}}, %{"type" => "turn.error", "takeaway" => tk}] = Enum.take(evs, 2)
      refute e1 == "error"
      refute tk == "turn failed: error"
    end

    test "summary error \"error\" falls back to the frame reason (daemon restarted)" do
      evs =
        Native.protocol_events(
          link(%{
            "ev" => "turn_failed",
            "id" => "j:tf:10",
            "sid" => "s_1",
            "reason" => "daemon restarted",
            "turn" => %{"outcome" => "errored", "error" => "error"}
          })
        )

      assert %{"type" => "turn.error", "takeaway" => "turn failed: daemon restarted"} =
               Enum.find(evs, &(&1["type"] == "turn.error"))
    end
  end
end
