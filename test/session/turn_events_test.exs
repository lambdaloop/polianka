Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.TurnEventsTest do
  @moduledoc "Steer acks (J2), turn.ended notes (C24), thinking (J16), model switches (J13/J14), context (J22), queue (J9), compaction continue (B6)."
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  setup do
    id = "te-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-te-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> status(id) == :idle end)
    :ok = Server.subscribe(id)
    {:ok, id: id, h: h}
  end

  defp wait(f, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> f.() end)
    |> Enum.find(fn v ->
      v ||
        (
          Process.sleep(20)
          System.monotonic_time(:millisecond) > deadline
        )
    end)

    f.() || flunk("timed out")
  end

  defp status(id),
    do:
      (try do
         Server.info(id).status
       catch
         _, _ -> nil
       end)

  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)
  defp push(h, ev), do: FakeHarness.push(h, Map.put(ev, "session_id", "fake-1"))

  # a cut turn ends the daemon's turn: the session is idle before the stop is delivered
  defp cut(h, ev) do
    FakeHarness.settle(h, "fake-1")
    push(h, ev)
  end

  defp turn_end(id) do
    receive do
      {:session_event, ^id, %{"ev" => e, "turn" => t}} when e in ~w(turn_done turn_failed turn_stopped) -> t
    after
      3_000 -> flunk("no turn end")
    end
  end

  test "a user row with a command id says whether it opens the turn; Native turns it into turn.started (message read)",
       %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on", cmd_id: "cmd-first", actor: "human")

    assert_receive {:session_event, ^id,
                    %{"ev" => "user", "text" => "hold on", "cmd_id" => "cmd-first", "new_turn" => true} = first},
                   2_000

    :ok = Server.steer(id, "second", cmd_id: "cmd-steer", actor: "human")
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    [%{"client_id" => cid}] = reqs(h, "soft_interrupt")
    push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => [cid], "point" => "after_tool"})

    assert_receive {:session_event, ^id,
                    %{"ev" => "user", "text" => "second", "cmd_id" => "cmd-steer", "new_turn" => false} = steer},
                   2_000

    :ok = FakeHarness.release(h)
    wait(fn -> status(id) == :idle end)

    for {row, cmd, new?} <- [{first, "cmd-first", true}, {steer, "cmd-steer", false}] do
      evs = row |> Map.put("sid", "s_1") |> Server.link_event() |> Polianka.EdgeLink.Native.protocol_events()
      assert %{"payload" => %{"cmd_id" => ^cmd, "new_turn" => ^new?}} = Enum.find(evs, &(&1["type"] == "turn.started"))
    end
  end

  test "what Lili attached rides on her durable user row and its transcript entry", %{id: id} do
    a = %{"sha256" => String.duplicate("e", 64), "name" => "paper.pdf", "bytes" => 2048, "mime" => "application/pdf"}
    :ok = Server.send_message(id, "read it", cmd_id: "cmd-att", actor: "human", attachments: [a, %{"sha256" => "bad"}])

    assert_receive {:session_event, ^id, %{"ev" => "user", "text" => "read it", "attachments" => [^a]} = row}, 2_000
    [e] = row |> Map.put("sid", "s_1") |> Server.link_event() |> Polianka.EdgeLink.Native.entries()
    assert e["kind"] == "user" and e["attachments"] == [a]
  end

  test "J2: a steer's transcript row waits for jcode's injection ack", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    :ok = Server.steer(id, "go left")
    assert_receive {:session_event, ^id, %{"ev" => "queue_update", "steering" => ["go left"]}}, 2_000
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    [%{"content" => "go left", "urgent" => false, "client_id" => cid}] = reqs(h, "soft_interrupt")
    refute_receive {:session_event, ^id, %{"ev" => "user", "text" => "go left"}}, 200
    push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => [cid], "point" => "after_tool"})
    assert_receive {:session_event, ^id, %{"ev" => "user", "text" => "go left"}}, 2_000
    assert_receive {:session_event, ^id, %{"ev" => "queue_update", "steering" => []}}, 2_000
    :ok = FakeHarness.release(h)
    wait(fn -> status(id) == :idle end)
    assert for(%{"content" => c} <- reqs(h, "send_message"), do: c) == ["hold on"]
  end

  test "J2: a steer not injected by the turn end is cancelled and sent as the next message", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    :ok = Server.steer(id, "go right")
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    [%{"client_id" => cid}] = reqs(h, "soft_interrupt")
    :ok = FakeHarness.release(h)
    Polianka.TestWait.until(fn -> reqs(h, "cancel_soft_interrupts") != [] end)
    assert [%{"client_ids" => [^cid]}] = reqs(h, "cancel_soft_interrupts")
    # jcode answers the cancel at once; the steer goes back to the queue only then
    push(h, %{"ev" => "soft_interrupts_cancelled", "cancelled" => [cid], "not_queued" => []})
    Polianka.TestWait.until(fn -> length(reqs(h, "send_message")) == 2 end)
    assert for(%{"content" => c} <- reqs(h, "send_message"), do: c) == ["hold on", "go right"]
    assert_receive {:session_event, ^id, %{"ev" => "user", "text" => "go right"}}, 2_000
  end

  test "J9: queued follow-ups publish queue_update", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    :ok = Server.send_message(id, "later")
    assert_receive {:session_event, ^id, %{"ev" => "queue_update", "follow_up" => ["later"], "steering" => []}}, 2_000
    assert {:ok, 1} = Server.clear_queue(id)
    assert_receive {:session_event, ^id, %{"ev" => "queue_update", "follow_up" => []}}, 2_000
    :ok = FakeHarness.release(h)
  end

  test "C24/C26: turn.ended carries who stopped the turn; jcode never sees stopped_by", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    by = %{"by" => "lili", "via" => "web"}
    :ok = Server.request(id, %{req: "cancel", stopped_by: by})
    wait(fn -> reqs(h, "cancel") != [] end)
    [c] = reqs(h, "cancel")
    refute Map.has_key?(c, "stopped_by")
    push(h, %{"ev" => "turn_stopped", "reason" => "cancelled"})
    t = turn_end(id)
    assert t["outcome"] == "aborted"
    assert t["stopped_by"] == by
    refute Map.has_key?(t, "interrupted_by")
  end

  test "C24: send-now interruption, retries and a quiet turn reach the turn summary", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    :ok = Server.send_message(id, "now")
    {:ok, %{sent: true}} = Server.send_now(id)
    push(h, %{"ev" => "connection_phase", "phase" => "retrying (2/4)"})
    push(h, %{"ev" => "tool_call", "call_id" => "c1", "name" => "hub_status", "input" => %{"quiet" => true}})
    push(h, %{"ev" => "turn_stopped", "reason" => "interrupted"})
    t = turn_end(id)
    assert t["interrupted_by"] == "send_now"
    refute Map.has_key?(t, "stopped_by")
    assert %{"count" => 1} = t["retried"]
    assert t["quiet"] == true
  end

  test "J16: reasoning deltas close into a thinking row before the text", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    push(h, %{"ev" => "reasoning_delta", "text" => "let me "})
    push(h, %{"ev" => "reasoning_delta", "text" => "think"})
    :ok = FakeHarness.release(h)
    assert_receive {:session_event, ^id, %{"ev" => "thinking", "text" => "let me think", "id" => tid}}, 2_000
    assert is_binary(tid)
    assert_receive {:session_event, ^id, %{"ev" => "text_done"}}, 2_000
  end

  test "J13/J14: model and thinking switches emit model_change", %{id: id, h: h} do
    push(h, %{"ev" => "model_info", "provider" => "claude", "model" => "claude-sonnet-4-6", "reasoning_effort" => "low"})

    # the first served model reaches the session row silently (no transcript divider)
    assert_receive {:session_event, ^id,
                    %{
                      "ev" => "model_change",
                      "silent" => true,
                      "model" => "anthropic/claude-sonnet-4-6",
                      "level" => "low"
                    }},
                   2_000

    push(h, %{"ev" => "model_info", "provider" => "claude", "model" => "claude-sonnet-4-6", "reasoning_effort" => "low"})

    # the same model and effort again: no divider, but the node row is re-set to the level jcode runs (a planned,
    # recorded or adopted value may have overwritten it since the last change)
    assert_receive {:session_event, ^id,
                    %{"ev" => "applied", "model" => "anthropic/claude-sonnet-4-6", "level" => "low"}},
                   2_000

    refute_receive {:session_event, ^id, %{"ev" => "model_change"}}, 300
    push(h, %{"ev" => "model_info", "provider" => "claude", "model" => "claude-opus-4-7", "reasoning_effort" => "low"})

    assert_receive {:session_event, ^id,
                    %{
                      "ev" => "model_change",
                      "text" => "anthropic/claude-opus-4-7",
                      "model" => "anthropic/claude-opus-4-7"
                    }},
                   2_000

    push(h, %{"ev" => "model_info", "provider" => "claude", "model" => "claude-opus-4-7", "reasoning_effort" => "high"})

    assert_receive {:session_event, ^id, %{"ev" => "model_change", "text" => "thinking: high", "level" => "high"}},
                   2_000
  end

  test "J22: session info carries context usage from token_usage", %{id: id, h: h} do
    assert Server.info(id).context == nil
    :ok = Server.send_message(id, "hold on")
    push(h, %{"ev" => "model_info", "provider" => "claude", "model" => "claude-sonnet-4-5"})

    push(h, %{
      "ev" => "token_usage",
      "input" => 1000,
      "cache_read_input" => 9000,
      "cache_creation_input" => 0,
      "output" => 10
    })

    wait(fn -> Server.info(id).context != nil end)
    assert %{"tokens" => 10_000, "contextWindow" => 200_000, "percent" => 5.0} = Server.info(id).context
    :ok = FakeHarness.release(h)
    assert %{"context" => %{"tokens" => 10_000, "context_window" => 200_000}} = turn_end(id)
  end

  test "B6: a compaction then a failed turn with nothing following queues one continue", %{id: id, h: h} do
    Application.put_env(:polianka, :test_session_continue_ms, 100)
    on_exit(fn -> Application.delete_env(:polianka, :test_session_continue_ms) end)
    :ok = Server.send_message(id, "hold on")
    push(h, %{"ev" => "compaction", "trigger" => "auto"})
    push(h, %{"ev" => "turn_failed", "reason" => "stream ended"})
    Polianka.TestWait.until(fn -> length(reqs(h, "send_message")) == 2 end)
    [_, %{"content" => c}] = reqs(h, "send_message")
    assert c =~ "Your context was compacted"
  end

  test "B6: no continue after a failed turn without a compaction", %{id: id, h: h} do
    Application.put_env(:polianka, :test_session_continue_ms, 50)
    on_exit(fn -> Application.delete_env(:polianka, :test_session_continue_ms) end)
    :ok = Server.send_message(id, "hold on")
    push(h, %{"ev" => "turn_failed", "reason" => "stream ended"})
    Process.sleep(300)
    assert length(reqs(h, "send_message")) == 1
  end

  test "hub_session waits for jcode's history so a TUI prompt typed mid-turn counts", %{h: h} do
    push(h, %{
      "ev" => "tool_call",
      "name" => "hub_session",
      "call_id" => "c1",
      "input" => %{"op" => "complete", "name" => "kid"}
    })

    wait(fn -> reqs(h, "get_history") != [] end)
    [%{"id" => rid}] = reqs(h, "get_history")
    Process.sleep(100)
    assert reqs(h, "tool_result") == []

    push(h, %{"ev" => "history", "reply_to" => rid, "messages" => [%{"role" => "user", "content" => "mark stuff done"}]})

    wait(fn -> Enum.any?(reqs(h, "tool_result"), &(&1["call_id"] == "c1")) end)
  end

  test "a prompt noted by the runtime counts for hub_session even while it waits in the queue", %{id: id, h: _h} do
    :ok = Server.send_message(id, "hold on")
    :ok = Server.send_message(id, "okay mark it done")
    {_, d} = :sys.get_state(Server.via(id))
    refute match?(%{"text" => "okay mark it done"}, Map.get(d, :last_human))
    :ok = Server.note_human(id, "okay mark it done")
    {_, d} = :sys.get_state(Server.via(id))
    assert %{"text" => "okay mark it done", "at" => at} = Map.get(d, :last_human)
    assert at >= (Map.get(d, :last_settled_at) || 0)
  end

  defp hub_call(h, cid),
    do:
      push(h, %{
        "ev" => "tool_call",
        "name" => "hub_session",
        "call_id" => cid,
        "input" => %{"op" => "complete", "name" => "kid"}
      })

  defp result?(h, cid), do: Enum.any?(reqs(h, "tool_result"), &(&1["call_id"] == cid))

  test "a get_history error reply releases the gated call", %{h: h} do
    hub_call(h, "c1")
    wait(fn -> reqs(h, "get_history") != [] end)
    [%{"id" => rid}] = reqs(h, "get_history")
    push(h, %{"ev" => "error", "reply_to" => rid, "message" => "nope"})
    wait(fn -> result?(h, "c1") end)
  end

  test "an oversized history is fetched once, not re-downloaded per gated call", %{h: h} do
    hub_call(h, "c1")
    wait(fn -> reqs(h, "get_history") != [] end)
    [%{"id" => rid}] = reqs(h, "get_history")
    push(h, %{"ev" => "frame_dropped", "orig_ev" => "history", "reply_to" => rid, "bytes" => 20_000_000})
    wait(fn -> result?(h, "c1") end)
    hub_call(h, "c2")
    wait(fn -> result?(h, "c2") end)
    assert length(reqs(h, "get_history")) == 1
  end

  test "an unanswered get_history times out and releases the gated call", %{h: h} do
    Application.put_env(:polianka, :test_session_history_timeout_ms, 200)
    on_exit(fn -> Application.delete_env(:polianka, :test_session_history_timeout_ms) end)
    hub_call(h, "c1")
    wait(fn -> reqs(h, "get_history") != [] end)
    wait(fn -> result?(h, "c1") end)
  end

  test "a dropped oversized tool_call is answered with an error, not left hanging", %{h: h} do
    push(h, %{"ev" => "frame_dropped", "orig_ev" => "tool_call", "call_id" => "big1", "bytes" => 20_000_000})
    wait(fn -> Enum.any?(reqs(h, "tool_result"), &(&1["call_id"] == "big1" and &1["error"] =~ "too large")) end)
  end

  # a hub reload spans the turn: the reattach marks it (Connect.relaunch_notes/4); the streak is what Turns counts
  defp mark_reload(id, streak \\ 0),
    do:
      :sys.replace_state(Server.via(id), fn {st, d} ->
        {st, d |> Map.put(:reload_turn, true) |> Map.put(:cut_streak, streak)}
      end)

  defp sent(h), do: for(%{"content" => c} <- reqs(h, "send_message"), do: c)

  defp ordered_sends(h),
    do: for(%{"req" => r} = f <- FakeHarness.frames(h), r in ["send_message", "soft_interrupt"], do: {r, f["content"]})

  defp state(id), do: elem(:sys.get_state(Server.via(id)), 1)

  test "a reload cut mid-tool is resumed, not reported: one poke names the tool and says its result was lost", %{
    id: id,
    h: h
  } do
    :ok = Server.send_message(id, "hold on")
    wait(fn -> sent(h) != [] end)
    mark_reload(id)
    push(h, %{"ev" => "tool_call", "call_id" => "c1", "name" => "hub_status", "input" => %{}})
    cut(h, %{"ev" => "turn_stopped", "reason" => "failure", "message" => "stream closed"})
    t = turn_end(id)
    assert t["outcome"] == "resumed"
    refute Map.has_key?(t, "stopped_by")
    wait(fn -> length(sent(h)) == 2 end)
    [_, poke] = sent(h)
    assert poke =~ "[polianka] The system reloaded; your turn was interrupted at "
    assert poke =~ "during `hub_status`"
    assert poke =~ "The `hub_status` call's result was lost"
    refute_receive {:session_event, ^id, %{"ev" => "turn_stopped", "turn" => %{"outcome" => "aborted"}}}, 100
  end

  test "a reload cut between tools: the poke gives the time and no tool", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    wait(fn -> sent(h) != [] end)
    mark_reload(id)
    cut(h, %{"ev" => "turn_stopped", "reason" => "crash"})
    assert turn_end(id)["outcome"] == "resumed"
    wait(fn -> length(sent(h)) == 2 end)
    [_, poke] = sent(h)
    assert poke =~ ~r/interrupted at \d\d:\d\d:\d\dZ\. Continue where you left off\.$/
    refute poke =~ "during"
  end

  test "a reload cut with a queued Lili message: the poke goes first, the message follows as a steer", %{
    id: id,
    h: h
  } do
    :ok = Server.send_message(id, "hold on")
    :ok = Server.send_message(id, "later")
    assert_receive {:session_event, ^id, %{"ev" => "queue_update", "follow_up" => ["later"]}}, 2_000
    mark_reload(id)
    cut(h, %{"ev" => "turn_stopped", "reason" => "failure"})
    assert turn_end(id)["outcome"] == "resumed"
    wait(fn -> length(ordered_sends(h)) == 3 end)
    [_, {"send_message", poke}, {"soft_interrupt", later}] = ordered_sends(h)
    assert poke =~ "[polianka] The system reloaded"
    assert later =~ "later"
  end

  test "a cut that already repeated three times in a row is reported, not resumed again", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    wait(fn -> sent(h) != [] end)
    mark_reload(id, 3)
    cut(h, %{"ev" => "turn_stopped", "reason" => "failure"})
    assert turn_end(id)["outcome"] == "aborted"
    assert [_] = sent(h)
    assert state(id).cut_streak == 0
    assert :queue.is_empty(state(id).follow_ups)
  end

  test "a stop the user asked for is never a reload cut: no poke, reported as aborted", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    wait(fn -> sent(h) != [] end)
    mark_reload(id)
    :ok = Server.request(id, %{req: "cancel", stopped_by: %{"by" => "lili", "via" => "web"}})
    wait(fn -> reqs(h, "cancel") != [] end)
    cut(h, %{"ev" => "turn_stopped", "reason" => "failure"})
    t = turn_end(id)
    assert t["outcome"] == "aborted"
    assert t["stopped_by"] == %{"by" => "lili", "via" => "web"}
    assert [_] = sent(h)
  end

  test "a clean turn end resets the cut streak", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    wait(fn -> sent(h) != [] end)
    mark_reload(id, 2)
    push(h, %{"ev" => "turn_done"})
    assert turn_end(id)["outcome"] == "done"
    assert state(id).cut_streak == 0
    refute Map.get(state(id), :reload_turn)
  end
end
