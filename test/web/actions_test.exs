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
