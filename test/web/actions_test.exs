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

  defmodule FakeCore do
    use GenServer
    def init(t), do: {:ok, t}
    def handle_call({:owner, sid}, _, t), do: {:reply, if(sid != nil, do: "ws1"), t}

    def handle_call({:command, edge, idem_key, cmd, ttl}, _, t),
      do:
        (
          send(t, {:core_cmd, edge, idem_key, cmd, ttl})
          {:reply, :ok, t}
        )
  end

  test "broker card answered remotely → EdgeLink broker_answer command to the session's edge", c do
    aid = "br#{System.unique_integer([:positive])}"

    opts = [
      %{"id" => "once", "label" => "Run once"},
      %{"id" => "topic24", "label" => "24h"},
      %{"id" => "deny", "label" => "Deny"}
    ]

    {:ok, _} = PoliankaWeb.Read.table(c.topic, "asks", [])

    {:ok, _} =
      Topic.append(c.topic, [
        Fixtures.ev(c.child, "ask.created", %{
          "id" => aid,
          "node" => c.child,
          "takeaway" => "Run sbatch",
          "irreversible_class" => "jobs",
          "status" => "open",
          "options" => opts
        })
      ])

    {:ok, core} = GenServer.start_link(FakeCore, self())
    r = Actions.answer_ask(aid, "once", topic: c.topic, broker: :no_such_broker, edge_core: core, approver: "lili")
    assert_receive {:core_cmd, "ws1", "broker:" <> ^aid, cmd, ttl}, 2000

    assert cmd == %{
             "op" => "broker_answer",
             "ask" => aid,
             "option" => "once",
             "approver" => "lili",
             "session" => c.child
           }

    assert ttl > 0
    # the card itself still resolves on the session (answer_ask), which skips broker delivery
    check(c, r, "answer_ask", %{"ask" => aid, "option" => "once"})
  end

  defmodule RefusingBroker do
    use GenServer
    def init(t), do: {:ok, t}

    def handle_call(msg, _, t),
      do:
        (
          send(t, {:broker_call, msg})
          {:reply, {:error, :expired}, t}
        )
  end

  test "a broker refusal is returned and the card is not answered", c do
    aid = "br#{System.unique_integer([:positive])}"
    {:ok, _} = PoliankaWeb.Read.table(c.topic, "asks", [])

    {:ok, _} =
      Topic.append(c.topic, [
        Fixtures.ev(c.child, "ask.created", %{
          "id" => aid,
          "node" => c.child,
          "takeaway" => "Run sbatch",
          "irreversible_class" => "jobs",
          "status" => "open",
          "options" => ["once", "deny"]
        })
      ])

    {:ok, b} = GenServer.start_link(RefusingBroker, self())
    assert Actions.answer_ask(aid, "once", topic: c.topic, broker: b) == {:error, {:broker, :expired}}
    assert_receive {:broker_call, {:approve, ^aid, "lili", "once"}}
    {:ok, rows} = PoliankaWeb.Read.table(c.topic, "asks", [])
    assert Enum.find(rows, &(&1["id"] == aid))["status"] == "open"
  end

  test "archive/unarchive an unknown topic is an error, not a crash" do
    assert {:error, m1} = Actions.archive_topic("t-nope-#{System.unique_integer([:positive])}")
    assert {:error, m2} = Actions.unarchive_topic("t-nope-#{System.unique_integer([:positive])}")
    assert is_binary(m1) and is_binary(m2)
  end

  test "#7: a typed answer naming no option is refused when free text is off; review edit/reject need a note", c do
    aid = "ft#{System.unique_integer([:positive])}"
    rid = "rv#{System.unique_integer([:positive])}"
    {:ok, _} = PoliankaWeb.Read.table(c.topic, "asks", [])

    {:ok, _} =
      Topic.append(c.topic, [
        Fixtures.ev(c.child, "ask.created", %{
          "id" => aid,
          "node" => c.child,
          "takeaway" => "Pick",
          "status" => "open",
          "allow_free_text" => false,
          "options" => [%{"id" => "a", "label" => "Alpha"}, %{"id" => "b", "label" => "Beta"}]
        }),
        Fixtures.ev(c.child, "ask.created", %{
          "id" => rid,
          "node" => c.child,
          "kind" => "review",
          "takeaway" => "Review",
          "status" => "open",
          "options" => ["accept", "edit", "reject"]
        })
      ])

    assert {:error, {:bad_arg, "option must be one of a, b"}} = Actions.answer_ask(aid, "Gamma", topic: c.topic)
    assert {:error, {:bad_arg, "edit/reject need a note"}} = Actions.answer_ask(rid, "reject", topic: c.topic)
    check(c, Actions.answer_ask(aid, "Beta", topic: c.topic), "answer_ask", %{"ask" => aid, "option" => "b"})
  end

  test "an access answer from the web carries the card's record, so the edge runs the grant", c do
    aid = "ac#{System.unique_integer([:positive])}"
    {:ok, _} = PoliankaWeb.Read.table(c.topic, "asks", [])

    {:ok, _} =
      Topic.append(c.topic, [
        Fixtures.ev(c.child, "ask.created", %{
          "id" => aid,
          "node" => c.child,
          "takeaway" => "Allow a write",
          "status" => "open",
          "irreversible_class" => "access",
          "access" => %{"op" => "request", "add" => %{"write" => ["src/**"]}},
          "options" => ["allow", "deny"]
        })
      ])

    id = check(c, Actions.answer_ask(aid, "allow", topic: c.topic), "answer_ask", %{"ask" => aid, "option" => "allow"})
    {:ok, cmd} = Topic.get_command(c.topic, id)
    assert get_in(cmd, ["args", "ask_record", "irreversible_class"]) == "access"
    assert get_in(cmd, ["args", "ask_record", "access", "op"]) == "request"
  end

  test "question-set asks: a bare answer from the card goes to its only question, a bigger set needs answers", c do
    one = "q1#{System.unique_integer([:positive])}"
    two = "q2#{System.unique_integer([:positive])}"
    {:ok, _} = PoliankaWeb.Read.table(c.topic, "asks", [])

    {:ok, _} =
      Topic.append(c.topic, [
        # the live shape: one free-text question without options
        Fixtures.ev(c.child, "ask.created", %{
          "id" => one,
          "node" => c.child,
          "takeaway" => "7 ideas posted",
          "status" => "open",
          "allow_partial" => true,
          "questions" => [
            %{"id" => "q1", "question" => "Which idea should run next?", "options" => [], "recommended" => nil}
          ]
        }),
        Fixtures.ev(c.child, "ask.created", %{
          "id" => two,
          "node" => c.child,
          "takeaway" => "Two things",
          "status" => "open",
          "allow_partial" => true,
          "questions" => [
            %{
              "id" => "a",
              "question" => "Which?",
              "options" => [%{"id" => "x", "label" => "Ex"}, %{"id" => "y", "label" => "Why"}],
              "recommended" => "x"
            },
            %{
              "id" => "b",
              "question" => "Which many?",
              "multi" => true,
              "options" => ["m", "n"],
              "recommended" => ["m"]
            }
          ]
        })
      ])

    check(c, Actions.answer_ask(one, "try idea 3", topic: c.topic), "answer_ask", %{
      "ask" => one,
      "answers" => %{"q1" => %{"text" => "try idea 3"}}
    })

    r = Actions.answer_ask(one, %{"text" => "idea 4"}, topic: c.topic, idem_key: "i4")
    check(c, r, "answer_ask", %{"ask" => one, "answers" => %{"q1" => %{"text" => "idea 4"}}})

    # several questions: a bare answer is still refused, with the shape in the message; `answers` goes through
    assert {:error, {:bad_arg, "answers: {a, b: " <> _}} = Actions.answer_ask(two, "Ex", topic: c.topic)
    ans = %{"a" => %{"option" => "y"}, "b" => %{"options" => ["m", "n"]}}

    check(c, Actions.answer_ask(two, %{"answers" => ans}, topic: c.topic), "answer_ask", %{
      "ask" => two,
      "answers" => ans
    })

    # partial: a skipped question is fine
    check(
      c,
      Actions.answer_ask(two, %{"answers" => %{"a" => %{"option" => "x"}}}, topic: c.topic, idem_key: "p1"),
      "answer_ask",
      %{"ask" => two}
    )
  end

  test "op mapping", c do
    t = [topic: c.topic]

    check(c, Actions.send(c.child, "hi"), "rpc", %{
      "rpc" => %{"type" => "prompt", "message" => "hi", "streamingBehavior" => "steer"}
    })

    check(c, Actions.send(c.child, "hi", mode: :steer), "rpc", %{"rpc" => %{"type" => "steer", "message" => "hi"}})
    check(c, Actions.abort(c.child), "rpc", %{"rpc" => %{"type" => "abort"}})
    check(c, Actions.answer_ask(c.ask, "A", t), "answer_ask", %{"ask" => c.ask, "option" => "A"})
    # access/action/start cards carry %{"id", "label"} options: the root gets the id, from either
    check(c, Actions.answer_ask(c.access_ask, "allow", t), "answer_ask", %{"ask" => c.access_ask, "option" => "allow"})
    check(c, Actions.answer_ask(c.access_ask, "Deny", t), "answer_ask", %{"ask" => c.access_ask, "option" => "deny"})

    check(c, Actions.set_model(c.child, "anthropic/opus", "high"), "rpc", %{
      "rpc" => %{"type" => "set_model", "provider" => "anthropic", "modelId" => "opus", "level" => "high"}
    })

    check(c, Actions.complete(c.child), "complete_session", %{
      "node" => c.child,
      "when" => "after_turn",
      "children" => "complete"
    })

    # the fake edge never answers: don't wait the 45 s host-answer window, only check the command pushed
    check(c, Actions.resume(c.child, resume_wait_ms: 100), "resume", %{"node" => c.child, "reason" => "manual"})
    check(c, Actions.kill(c.child), "kill", %{"node" => c.child})
    check(c, Actions.reopen(c.child), "reopen_session", %{"node" => c.child})

    check(c, Actions.reject_result(c.result, "no", t), "review_result", %{
      "result" => c.result,
      "status" => "rejected",
      "note" => "no"
    })

    check(c, Actions.confirm_ledger(c.ledger, t), "ledger", %{"op" => "append"})
    check(c, Actions.check_watch(c.watch, t), "watch_ctl", %{"watch" => c.watch, "op" => "check_now"})
    check(c, Actions.adopt("pr_1", t), "proposal_resolve", %{"proposal" => "pr_1", "outcome" => "adopted"})
    check(c, Actions.reject_proposal("pr_1", t), "proposal_resolve", %{"proposal" => "pr_1", "outcome" => "rejected"})
    check(c, Actions.defer_proposal("pr_1", t), "proposal_resolve", %{"proposal" => "pr_1", "outcome" => "deferred"})
  end

  test "archive: only finished sessions, never the manager; unarchive restores", c do
    sess = fn ->
      {:ok, rows} = PoliankaWeb.Read.table(c.topic, "sessions", [])
      Enum.find(rows, &(&1["id"] == c.child))
    end

    assert {:error, :live_session} = Actions.archive(c.child)
    assert {:error, :manager_cannot_archive} = Actions.archive(c.root)
    {:ok, _} = Topic.append(c.topic, [Fixtures.ev(c.child, "session.completed", %{"outcome" => "done"})])
    assert {:ok, %{"archived" => true}} = Actions.archive(c.child)
    assert sess.()["archived_at"] not in [nil, ""]
    assert {:ok, %{"archived" => true}} = Actions.archive(c.child)
    assert {:ok, %{"archived" => false}} = Actions.unarchive(c.child)
    assert sess.()["archived_at"] in [nil, ""]
  end

  test "idem_key dedups", c do
    a = Actions.complete(c.child, idem_key: "k1")
    b = Actions.complete(c.child, idem_key: "k1")
    assert a == b
  end

  test "sending to a complete session reopens it with the message", c do
    {:ok, _} =
      Polianka.EventStore.append(
        PoliankaWeb.Fixtures.store(),
        c.topic,
        [PoliankaWeb.Fixtures.ev(c.child, "session.completed", %{"outcome" => "done"})],
        5_000
      )

    check(c, Actions.send(c.child, "one more"), "reopen_session", %{"node" => c.child, "text" => "one more"})
  end

  test "bad args", c do
    assert {:error, {:bad_arg, _}} = Actions.send(c.child, "  ")
    assert {:error, {:bad_arg, _}} = Actions.set_model(c.child, nil, nil)
    assert {:error, {:bad_arg, _}} = Actions.adopt("pr_1")
    assert {:error, :not_found} = Actions.kill("s_nope")
  end

  describe "audit #3 write ops" do
    test "root commands: op + args", c do
      t = [topic: c.topic]
      check(c, Actions.pause(c.child), "pause", %{"node" => c.child})
      check(c, Actions.clear_queue(c.child), "rpc", %{"rpc" => %{"type" => "clear_queue"}})
      check(c, Actions.send_now(c.child), "rpc", %{"rpc" => %{"type" => "abort", "send_now" => true}})
      check(c, Actions.handoff(c.child, "after_task"), "handoff", %{"node" => c.child, "when" => "after_task"})
      check(c, Actions.set_autonomy(c.child, "ask"), "set_autonomy", %{"node" => c.child, "level" => "ask"})
      check(c, Actions.hold(c.topic), "set_autonomy", %{"node" => nil, "level" => "hold"})
      check(c, Actions.pause_all(c.topic), "pause_all", %{"resume" => false})
      check(c, Actions.pause_all(c.topic, resume: true), "pause_all", %{"resume" => true})
      check(c, Actions.relaunch_root(c.topic), "relaunch_root", %{})

      check(c, Actions.topic_settings(c.topic, %{"auto_relaunch" => "on"}), "topic_settings", %{
        "patch" => %{"auto_relaunch" => true}
      })

      check(c, Actions.accept_result(c.result, t), "review_result", %{"result" => c.result, "status" => "accepted"})

      check(c, Actions.request_review(c.result, Keyword.put(t, :focus, "tests")), "request_review", %{
        "result" => c.result,
        "focus" => "tests"
      })

      check(c, Actions.withdraw_ask(c.ask, t), "answer_ask", %{"ask" => c.ask, "withdraw" => true})
      check(c, Actions.keep_assumption(c.ledger, t), "ledger", %{"op" => "append"})
      check(c, Actions.override_assumption(c.ledger, Keyword.put(t, :text, "use B")), "ledger", %{"op" => "supersede"})
      check(c, Actions.supersede_ledger(c.ledger, "new  text", t), "ledger", %{"op" => "supersede"})
      check(c, Actions.ledger_status(c.ledger, "pin", t), "ledger", %{"op" => "append"})
      check(c, Actions.ledger_status(c.ledger, "revert", t), "ledger", %{"op" => "revert"})
      check(c, Actions.revoke_policy(c.ledger, t), "ledger", %{"op" => "revert"})
      check(c, Actions.reset_guard(c.topic, "net"), "watch_ctl", %{"guard" => "net", "op" => "reset_guard"})

      check(c, Actions.allow_grant(c.topic, "upload", %{"hosts" => "a.example"}, "topic"), "grant", %{
        "op" => "create",
        "d12_class" => "upload",
        "scope" => %{"hosts" => ["a.example"]},
        "when" => "topic"
      })

      # legacy lifetimes all mean "until revoked"
      for w <- ~w(24h 7d topic),
          do:
            check(c, Actions.allow_all_actions(c.topic, w), "grant", %{
              "op" => "create",
              "d12_class" => "topic_action",
              "scope" => %{"actions" => ["*"]},
              "when" => "topic",
              "via" => "settings"
            })

      check(c, Actions.create_grant(c.topic, %{"d12_class" => "publish", "remotes" => "origin"}), "grant", %{
        "op" => "create",
        "d12_class" => "publish"
      })

      check(
        c,
        Actions.answer_ask(c.access_ask, %{"option" => "edit", "access" => %{"write" => ["src/"]}}, t),
        "answer_ask",
        %{"ask" => c.access_ask, "option" => "edit"}
      )
    end

    test "errors match TS", c do
      t = [topic: c.topic]
      assert {:error, {:bad_arg, _}} = Actions.handoff(c.child, "later")
      assert {:error, {:bad_arg, _}} = Actions.set_autonomy(c.child, "yolo")
      assert {:error, {:bad_arg, _}} = Actions.topic_settings(c.topic, %{"x" => 1})
      assert {:error, {:bad_arg, "Write the task first."}} = Actions.delegate(c.topic, " ")
      assert {:error, {:bad_arg, _}} = Actions.delegate(c.topic, "do it", mode: "nope")
      assert {:error, {:bad_arg, _}} = Actions.review_result(c.result, "meh", t)
      assert {:error, {:bad_arg, _}} = Actions.review_result(c.result, "accepted")
      assert {:error, :not_found} = Actions.accept_result("r_nope", t)
      assert {:error, {:bad_arg, _}} = Actions.ledger_status(c.ledger, "explode", t)
      assert {:error, {:bad_arg, _}} = Actions.supersede_ledger(c.ledger, "  ", t)
      assert {:error, {:bad_arg, _}} = Actions.override_assumption(c.ledger, t)
      assert {:error, :tracked_code_not_grantable} = Actions.allow_grant(c.topic, "tracked_code", %{}, "24h")
      assert {:error, {:grant_scope_too_broad, _}} = Actions.allow_grant(c.topic, "upload", %{"any" => true}, "24h")
      assert {:error, {:bad_arg, _}} = Actions.allow_grant(c.topic, "upload", %{"hosts" => "x"}, "forever")
      assert {:error, {:bad_arg, _}} = Actions.allow_all_actions(c.topic, "forever")
      assert {:error, {:refused, _}} = Actions.set_access(c.root, %{"write" => ["**"]})
      assert {:error, {:confirm_needed, _, ["commits"]}} = Actions.set_access(c.child, %{"commit" => true})

      check(c, Actions.set_access(c.child, %{"commit" => true}, confirm_widen: true), "set_access", %{
        "node" => c.child,
        "confirm_widen" => true
      })

      assert {:error, {:bad_arg, _}} = Actions.resolve_intent("i_x", "maybe")
      assert {:error, {:bad_arg, _}} = Actions.answer_ask(c.access_ask, %{"option" => "edit"}, t)
    end

    test "stop_all, resend, rename_topic (hub-side event)", c do
      assert {:ok, ids} = Actions.stop_all(c.topic)
      assert is_list(ids)

      case Actions.pause(c.child) do
        {:ok, id} ->
          assert {:ok, id2} = Actions.resend_command(id, topic: c.topic)
          assert id2 != id

        {:error, :offline_node} ->
          :ok
      end

      # the hub's apply path (`direct: true`): the `topic.renamed` append
      assert {:error, :empty_name} = Actions.rename_topic(c.topic, "  !! ", direct: true)
      assert {:ok, %{"name" => "renamed-topic"}} = Actions.rename_topic(c.topic, "Renamed Topic", direct: true)
    end

    test "stop_all reports the aborts that went out and fails only when none did" do
      alias PoliankaWeb.Actions.Topics
      assert {:ok, ["c1", "c3"]} = Topics.stop_result([{:ok, "c1"}, {:error, :offline_node}, {:ok, "c3"}])
      assert {:error, :offline_node} = Topics.stop_result([{:error, :offline_node}, {:error, :other}])
      assert {:ok, []} = Topics.stop_result([])
    end

    test "undo_rename walks back each rename and refuses a plan that moved on", c do
      d = [direct: true]
      assert {:ok, %{"from" => orig}} = Actions.rename_topic(c.topic, "Undo A", d)
      assert {:ok, %{"plan" => %{"to" => ^orig}, "hash" => h1}} = Actions.undo_rename_preview(c.topic)

      assert {:ok, _} = Actions.rename_topic(c.topic, "Undo B", d)
      assert {:error, :plan_changed} = Actions.undo_rename(c.topic, h1, d)

      assert {:ok, %{"plan" => %{"to" => "undo-a"}, "hash" => h2}} = Actions.undo_rename_preview(c.topic)
      assert {:ok, %{"name" => "undo-a"}} = Actions.undo_rename(c.topic, h2, d)

      assert {:ok, %{"plan" => %{"to" => ^orig}, "hash" => h3}} = Actions.undo_rename_preview(c.topic)
      assert {:ok, %{"name" => ^orig}} = Actions.undo_rename(c.topic, h3, d)
      assert {:error, :nothing_to_undo} = Actions.undo_rename_preview(c.topic)
    end

    test "rename_topic goes through MetaRec", c do
      alias Polianka.Records.Store
      alias Polianka.TopicLink.MetaRec
      {:ok, db} = Exqlite.Sqlite3.open(":memory:")
      Polianka.Records.Sql.create!(db)
      store = {:conn, db}
      o = [records_store: store]
      assert {:ok, %{"name" => "meta-old"}} = Actions.rename_topic(c.topic, "Meta Old", direct: true)

      # a wanted version as lili, the projection waits for the hub
      assert {:error, :empty_name} = Actions.rename_topic(c.topic, "  !! ", o)

      assert {:ok, %{"name" => "meta-new", "from" => "meta-old", "pending" => true}} =
               Actions.rename_topic(c.topic, "Meta New", o)

      assert %{data: %{"name" => "meta-new"}, writer: "lili"} = Store.get(store, "topic_meta", c.topic, "wanted")
      assert {:ok, "meta-old"} = MetaRec.name(c.topic)

      # the hub applies it with the direct path (no second wanted version)
      pair = Store.pair(store, "topic_meta", c.topic)

      assert {:ok, "renamed to meta-new"} =
               MetaRec.reconcile(pair, MetaRec.fetch({"topic_meta", c.topic}, %{store: store}), %{store: store})

      assert {:ok, "meta-new"} = MetaRec.name(c.topic)
      assert Store.get(store, "topic_meta", c.topic, "wanted").version == pair.wanted.version
    end

    test "topic_meta: an undo keeps its undo_of through the hub's apply, a manager's rename is the manager's", c do
      alias Polianka.Records.Store
      alias Polianka.TopicLink.MetaRec
      {:ok, db} = Exqlite.Sqlite3.open(":memory:")
      Polianka.Records.Sql.create!(db)
      store = {:conn, db}
      o = [records_store: store]
      {:ok, orig} = MetaRec.name(c.topic)

      apply! = fn ->
        pair = Store.pair(store, "topic_meta", c.topic)
        MetaRec.reconcile(pair, MetaRec.fetch({"topic_meta", c.topic}, %{store: store}), %{store: store})
      end

      assert {:ok, %{"pending" => true}} = Actions.rename_topic(c.topic, "undo-n1", o)
      assert {:ok, "renamed to undo-n1"} = apply!.()
      # a manager's rename (the CLI passes its writer): the wanted half names the manager
      assert {:ok, %{"pending" => true}} = Actions.rename_topic(c.topic, "undo-n2", o ++ [writer: "manager:s9"])
      assert %{writer: "manager:s9"} = Store.get(store, "topic_meta", c.topic, "wanted")
      assert {:ok, "renamed to undo-n2"} = apply!.()

      assert {:ok, %{"plan" => %{"to" => "undo-n1", "undo_of" => seq}, "hash" => h}} =
               Actions.undo_rename_preview(c.topic, o)

      assert {:ok, %{"name" => "undo-n1", "pending" => true}} = Actions.undo_rename(c.topic, h, o)
      assert %{data: %{"name" => "undo-n1", "undo_of" => ^seq}} = Store.get(store, "topic_meta", c.topic, "wanted")
      assert {:ok, "renamed to undo-n1"} = apply!.()
      assert {:ok, "undo-n1"} = MetaRec.name(c.topic)

      # the applied event reads as an undo: the next undo reaches the earlier rename, it does not flip back to undo-n2
      assert {:ok, %{"plan" => %{"to" => ^orig}}} = Actions.undo_rename_preview(c.topic, o)
    end

    test "topic_merge_preview and topic_move_preview only read", c do
      assert {:ok, %{"plan" => %{"blockers" => blockers, "sessions" => 2, "watches" => 1}}} =
               Actions.topic_merge_preview(c.topic, c.topic)

      assert "same_topic" in blockers
      assert {:error, :not_found} = Actions.topic_merge_preview(c.topic, "t_nope")

      free = Path.join(System.tmp_dir!(), "topic-move-#{System.unique_integer([:positive])}")
      assert {:ok, %{"plan" => plan, "hash" => h}} = Actions.topic_move_preview(c.topic, free)
      assert plan["to"] == free
      assert is_binary(h) and byte_size(h) == 16
      assert {:ok, %{"hash" => ^h}} = Actions.topic_move_preview(c.topic, free)
      refute File.exists?(free)

      assert {:ok, %{"plan" => %{"op" => "use_folder"}}} = Actions.topic_move_preview(c.topic, System.tmp_dir!())
      file = Path.join(System.tmp_dir!(), "topic-move-file-#{System.unique_integer([:positive])}")
      File.write!(file, "x")
      assert {:ok, %{"plan" => %{"blockers" => blockers}}} = Actions.topic_move_preview(c.topic, file)
      File.rm(file)
      assert "target_exists" in blockers
    end

    test "a topic with a blank folder row takes its folder from the topic registry", c do
      free = Path.join(System.tmp_dir!(), "topic-move-#{System.unique_integer([:positive])}")
      assert {:ok, %{"plan" => %{"blockers" => blockers}}} = Actions.topic_move_preview(c.topic, free)
      assert "no_folder" in blockers

      dir = Path.join(System.tmp_dir!(), "topics-#{System.unique_integer([:positive])}")
      cwd = Path.join(dir, "work")
      File.mkdir_p!(cwd)
      File.write!(Path.join(dir, "index.json"), JSON.encode!(%{c.topic => %{"slug" => "web", "cwd" => cwd}}))
      Polianka.Config.put_test(:machine_topics_dir, dir)
      on_exit(fn -> Polianka.Config.delete_test(:machine_topics_dir) end)

      assert {:ok, %{"plan" => %{"from" => ^cwd, "blockers" => blockers}}} = Actions.topic_move_preview(c.topic, free)
      refute "no_folder" in blockers
      assert {:ok, %{"folder" => ^cwd}} = PoliankaWeb.Actions.TopicMove.browse(c.topic, nil)
    end

    test "a move onto a shared folder and its undo keep the topic registry in step", c do
      dir = Path.join(System.tmp_dir!(), "topics-#{System.unique_integer([:positive])}")
      work = Path.join(dir, "work")
      shared = Path.join(dir, "shared")
      File.mkdir_p!(work)
      File.mkdir_p!(shared)
      other = %{"slug" => "other", "home" => "h", "cwd" => shared}
      reg = %{c.topic => %{"slug" => "web", "home" => "h", "cwd" => work}, "t_other" => other}
      File.write!(Path.join(dir, "index.json"), JSON.encode!(reg))
      Polianka.Config.put_test(:machine_topics_dir, dir)
      on_exit(fn -> Polianka.Config.delete_test(:machine_topics_dir) end)
      cwd = fn id -> Polianka.TopicNode.Registry.read(dir)[id]["cwd"] end

      {:ok, %{"plan" => %{"op" => "use_folder", "blockers" => []}, "hash" => h}} =
        Actions.topic_move_preview(c.topic, shared)

      assert {:ok, %{"registry" => {:ok, :updated}}} = Actions.topic_move(c.topic, shared, h)
      assert cwd.(c.topic) == shared
      assert Polianka.TopicNode.Registry.read(dir)["t_other"] == other
      assert Polianka.TopicNode.Registry.read(dir)[c.topic]["slug"] == "web"

      assert {:ok, %{"registry" => {:ok, :updated}}} = Actions.topic_move_undo(c.topic)
      assert cwd.(c.topic) == work
      assert Polianka.TopicNode.Registry.read(dir)["t_other"] == other

      # an entry an older move left behind is put right from the folder row
      File.write!(Path.join(dir, "index.json"), JSON.encode!(Map.put(reg, c.topic, %{reg[c.topic] | "cwd" => "/old"})))
      assert {:ok, :updated} = Actions.topic_registry_follow(c.topic)
      assert cwd.(c.topic) == work
      assert {:ok, :unchanged} = Actions.topic_registry_follow(c.topic)

      File.write!(Path.join(dir, "index.json"), JSON.encode!(%{"t_other" => other}))
      assert {:ok, :absent} = Actions.topic_registry_follow(c.topic)
      assert Polianka.TopicNode.Registry.read(dir) == %{"t_other" => other}
    end

    test "topic_merge and topic_move refuse a stale or blocked plan before touching anything", c do
      {:ok, %{"hash" => h}} = Actions.topic_merge_preview(c.topic, c.topic)
      assert {:error, :plan_changed} = Actions.topic_merge(c.topic, c.topic, "0000000000000000")
      assert {:error, {:blocked, blockers}} = Actions.topic_merge(c.topic, c.topic, h)
      assert "same_topic" in blockers

      free = Path.join(System.tmp_dir!(), "topic-move-#{System.unique_integer([:positive])}")
      assert {:error, :plan_changed} = Actions.topic_move(c.topic, free, "0000000000000000")
      assert {:error, :nothing_to_undo} = Actions.topic_move_undo(c.topic)
      assert {:error, :not_merged} = Actions.topic_merge_undo(c.topic, c.topic)
    end
  end
end
