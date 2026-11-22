defmodule PoliankaWeb.ActionsTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Actions, Fixtures}
  alias Polianka.Topic

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    {:ok, Fixtures.seed_topic()}
  end

  # offline topic: queueable ops are stored as commands, the rest are {:error, :offline_node}
  defp check(c, r, op, args) do
    case r do
      {:ok, id} ->
        {:ok, cmd} = Topic.get_command(c.topic, id)
        assert cmd["op"] == op
        assert Map.take(cmd["args"], Map.keys(args)) == args
        assert cmd["actor"] == "human" and cmd["via"] == "web"
        id

      {:error, :offline_node} ->
        :offline
    end
  end

  test "op mapping", c do
    t = [topic: c.topic]
    check(c, Actions.send(c.child, "hi"), "rpc", %{"rpc" => %{"type" => "prompt", "message" => "hi", "streamingBehavior" => "steer"}})
    check(c, Actions.send(c.child, "hi", mode: :steer), "rpc", %{"rpc" => %{"type" => "steer", "message" => "hi"}})
    check(c, Actions.abort(c.child), "rpc", %{"rpc" => %{"type" => "abort"}})
    check(c, Actions.answer_ask(c.ask, "A", t), "answer_ask", %{"ask" => c.ask, "option" => "A"})
    # access/action/start cards carry %{"id", "label"} options: the root gets the id, from either
    check(c, Actions.answer_ask(c.access_ask, "allow", t), "answer_ask", %{"ask" => c.access_ask, "option" => "allow"})
    check(c, Actions.answer_ask(c.access_ask, "Deny", t), "answer_ask", %{"ask" => c.access_ask, "option" => "deny"})
    check(c, Actions.set_model(c.child, "anthropic/opus", "high"), "rpc",
      %{"rpc" => %{"type" => "set_model", "provider" => "anthropic", "modelId" => "opus", "level" => "high"}})
    check(c, Actions.complete(c.child), "complete_session", %{"node" => c.child, "when" => "after_turn", "children" => "complete"})
    check(c, Actions.resume(c.child), "resume", %{"node" => c.child, "reason" => "manual"})
    check(c, Actions.kill(c.child), "kill", %{"node" => c.child})
    check(c, Actions.reopen(c.child), "reopen_session", %{"node" => c.child})
    check(c, Actions.reject_result(c.result, "no", t), "review_result", %{"result" => c.result, "status" => "rejected", "note" => "no"})
    check(c, Actions.confirm_ledger(c.ledger, t), "ledger", %{"op" => "append"})
    check(c, Actions.check_watch(c.watch, t), "watch_ctl", %{"watch" => c.watch, "op" => "check_now"})
    check(c, Actions.adopt("pr_1", t), "proposal_resolve", %{"proposal" => "pr_1", "outcome" => "adopted"})
    check(c, Actions.reject_proposal("pr_1", t), "proposal_resolve", %{"proposal" => "pr_1", "outcome" => "rejected"})
    check(c, Actions.defer_proposal("pr_1", t), "proposal_resolve", %{"proposal" => "pr_1", "outcome" => "deferred"})
  end

  test "archive: only finished sessions, never the manager; unarchive restores", c do
    sess = fn -> {:ok, rows} = PoliankaWeb.Read.table(c.topic, "sessions", []); Enum.find(rows, &(&1["id"] == c.child)) end
    assert {:error, :live_session} = Actions.archive(c.child)
    assert {:error, :manager_cannot_archive} = Actions.archive(c.root)
    {:ok, _} = Topic.append(c.topic, [Fixtures.ev(c.child, "session.completed", %{"outcome" => "done"})])
    assert {:ok, %{"archived" => true}} = Actions.archive(c.child)
    assert sess.()["archived_at"] not in [nil, ""]
    assert {:ok, %{"archived" => true}} = Actions.archive(c.child)
    assert {:ok, %{"archived" => false}} = Actions.unarchive(c.child)
    assert sess.()["archived_at"] in [nil, ""]
  end

  test "idem dedups", c do
    a = Actions.complete(c.child, idem: "k1")
    b = Actions.complete(c.child, idem: "k1")
    assert a == b
  end

  test "bad args", c do
    assert {:error, {:bad_arg, _}} = Actions.send(c.child, "  ")
    assert {:error, {:bad_arg, _}} = Actions.set_model(c.child, nil, nil)
    assert {:error, {:bad_arg, _}} = Actions.adopt("pr_1")
    assert {:error, :not_found} = Actions.kill("s_nope")
  end
end
