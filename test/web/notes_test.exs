defmodule PoliankaWeb.SessionLive.NotesNoticeTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive.Notes

  for t <- [
        "[polianka.mode] Mode changed: default → plan. Your access is unchanged.",
        "[polianka.studio_undo] Lili undid your turn 2: a.ex is back.",
        "[polianka.ledger_refresh] [polianka] ledger",
        "[polianka watch guard] blocked rm -rf",
        "[re: result r1 v2] [polianka] Lili accepted your result r1: \"x\".",
        "[2026-01-01T00:00:00Z] [from boss] hi",
        "[2026-01-01T00:00:00Z] ✔ w1 complete: done"
      ] do
    test "notice, not a user bubble: #{t}" do
      assert {[_], ""} = Notes.harness_split(unquote(t))
    end
  end

  test "labels" do
    assert %{label: "mode"} = Notes.harness_view("[polianka.mode] x") |> Map.take([:label])
    assert %{label: "watch guard"} = Notes.harness_view("[polianka watch guard] x") |> Map.take([:label])
  end

  test "multi-paragraph notice inside a batch does not leak into the bubble" do
    text = "[polianka] settle a\n\ndetails of a\n\n[polianka] settle b\n\nwhat should I do next?"
    {notes, human} = Notes.harness_split(text)
    assert length(notes) == 2
    assert human == "what should I do next?"
  end

  test "plain Lili text stays a bubble" do
    assert {[], "hello\n\nworld"} = Notes.harness_split("hello\n\nworld")
  end

  @agent "Agent w1 finished their work and is ready for more.\n\nLane plan:\n- [completed] fix x\n\nFinal response:\nDone, sha abc123."
  @swarm "🐝 **Swarm await finished**\n\nAwait satisfied: all 2 members ready.\n\n- w1: ready\n- w2: ready"
  @bg "**Background task** `0912ab` · cargo test · ✓ completed · exit 0\n\nlast lines:\nok"
  @msg "[polianka] message from w2 (reply with hub_send to: w2): build is green\n\nsecond para"

  test "swarm/background/agent notices fold, never a user bubble" do
    for t <- [@agent, @swarm, @bg, @msg] do
      assert {[n], ""} = Notes.harness_split(t), t
      assert n.kind == :minor
    end

    assert {[%{label: "agent", summary: "w1 finished · Done, sha abc123."}], ""} = Notes.harness_split(@agent)
    assert {[%{label: "swarm await finished"}], ""} = Notes.harness_split(@swarm)
    assert {[%{label: "background task"}], ""} = Notes.harness_split(@bg)
    assert {[%{k: "msg", from: "w2"}], ""} = Notes.harness_split(@msg)
  end

  test "batched jcode notices fold together" do
    {ns, human} = Notes.harness_split(@agent <> "\n\n" <> @swarm <> "\n\n" <> @bg)
    assert length(ns) == 3 and human == ""
  end

  test "the manager wake batch (needs + for information, mq_batch tag) is a system note, never Lili's bubble" do
    items = [
      %{"needs" => true, "kind" => "report", "item" => %{"name" => "w1"}, "line" => "w1 blocked: needs a grant"},
      %{"needs" => false, "line" => "w2 landed abc123"}
    ]

    for t <- [
          Polianka.Root.MgrQueue.digest_text(items) <> "\n[mq_batch mq_35ba453b19e6]",
          Polianka.Root.MgrQueue.digest_text([%{"needs" => false, "line" => "x done"}]) <> "\n[mq_batch mq_1]",
          Polianka.Root.MgrQueue.digest_text([%{"needs" => true, "line" => "a"}, %{"needs" => true, "line" => "b"}])
        ] do
      assert {[_ | _], ""} = Notes.harness_split(t), t
      assert Polianka.Notice.notice?(t), t
    end

    # Lili's text queued after a wake batch is still hers
    assert {[_ | _], "please deploy"} =
             Notes.harness_split(Polianka.Root.MgrQueue.digest_text(items) <> "\n\nplease deploy")
  end

  test "hub_run_approved outcomes are approved-run notes, never a user bubble" do
    v = Notes.harness_view("hub_run_approved brp171th2f6gj8e: exit 0 (323 ms)\nlaunched")
    assert %{label: "approved run", err: false} = Map.take(v, [:label, :err])
    assert %{err: true} = Notes.harness_view("hub_run_approved br1: exit 2 (10 ms)\nboom") |> Map.take([:err])
    assert {[_], ""} = Notes.harness_split("hub_run_approved br2: exit 0 (5 ms)\nok")
  end
end
