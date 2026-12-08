defmodule Polianka.ActionsRunnerTest do
  use ExUnit.Case, async: true
  alias Polianka.Actions.{Ctx, Decl, Runner, Server}
  alias Polianka.Edge.Runtime.Hosts

  @moduletag :tmp_dir

  # ------------------------------------------------------------------ setup helpers

  defp hub(dir, actions) do
    File.mkdir_p!(Path.join(dir, ".pi"))
    File.write!(Path.join(dir, ".pi/hub.json"), JSON.encode!(%{"actions" => actions}))
  end

  defp start(dir, extra \\ %{}) do
    me = self()

    deps =
      Map.merge(
        %{
          emit: fn t, n, p, tk -> send(me, {:ev, t, n, p, tk}) end,
          note: fn sid, text, wake -> send(me, {:note, sid, text, wake}) end,
          manager_line: fn sid, text -> send(me, {:mgr, sid, text}) end,
          post: fn attrs, s ->
            send(me, {:post, attrs, s})
            "p_1"
          end,
          who: fn
            "s1" -> %{name: "worker-1", mode: "build"}
            "s2" -> %{name: "worker-2", mode: "build"}
            "rev" -> %{name: "rev", mode: nil}
            "mgr" -> %{name: "manager", mode: nil, manager: true}
            _ -> nil
          end,
          env: fn -> [] end,
          # real git runs here; the budget only bounds the landed check, so give it room under load
          landed_ms: 15_000
        },
        extra
      )

    {:ok, pid} =
      Server.start_link(
        repo: dir,
        rt_dir: Path.join(dir, "rt"),
        dev_dir: Path.join(dir, "dev"),
        root_sid: "root",
        topic: "t_selftest",
        deps: deps,
        handoff_poll_ms: 100
      )

    pid
  end

  # 30 s, under the 60 s test timeout: a success returns at once, the bound only matters under load
  # on timeout, the wake notes seen so far go in the message: which step went quiet is the next question
  defp wait_note(sid, re, t \\ 30_000, seen \\ []) do
    receive do
      {:note, ^sid, text, true} -> if text =~ re, do: text, else: wait_note(sid, re, t, [text | seen])
    after
      t -> flunk("no note for #{sid} matching #{inspect(re)}; saw #{inspect(Enum.reverse(seen))}")
    end
  end

  # ------------------------------------------------------------------ declarations

  test "parses, validates args, refuses unknown keys" do
    {:ok, d} =
      Decl.parse_action("echo", %{
        "run" => "echo {msg}",
        "args" => %{"msg" => %{"pattern" => "[a-z]+"}},
        "approve" => "auto"
      })

    assert {:ok, %{"msg" => "hi"}} = Decl.validate_args(d, %{"msg" => "hi"})
    assert {:error, [_]} = Decl.validate_args(d, %{"msg" => "HI; rm"})
    assert {:error, [m]} = Decl.validate_args(d, %{"msg" => "a", "x" => "1"})
    assert m =~ "not an argument"
    assert {:error, _} = Decl.parse_action("bad", %{"run" => "x", "shell" => true})
  end

  # ------------------------------------------------------------------ runner (real MuonTrap)

  test "runner: echo ok, timeout, failing health with rollback", %{tmp_dir: dir} do
    log = Path.join(dir, "r.log")

    deps = %{
      exec: &Runner.default_exec/2,
      sleep: fn _ -> :ok end,
      now: fn -> System.system_time(:millisecond) end,
      log: Runner.log_sink(log),
      cwd: dir,
      env: nil
    }

    {:ok, d} = Decl.parse_action("e", %{"run" => "echo hello", "health" => "true"})
    r = Runner.run(d, %{}, deps)
    assert r.ok and r.outcome == "ok"
    assert File.read!(log) =~ "hello"

    {:ok, d} = Decl.parse_action("s", %{"run" => "sleep 5", "timeout_s" => 1})
    r = Runner.run(d, %{}, deps)
    assert r.outcome == "failed" and hd(r.steps).note =~ "timed out"

    {:ok, d} =
      Decl.parse_action("h", %{
        "run" => "rm -f flag",
        "health" => "test -f flag",
        "health_retries" => 1,
        "health_interval_s" => 0,
        "rollback" => "touch flag"
      })

    r = Runner.run(d, %{}, deps)
    assert r.outcome == "rolled_back" and r.failed_at == "health"
    assert Runner.outcome_line("h", r, true) =~ "✗ health failed → rolled back"
  end

  test "runner: a login shell that cannot start does not take the caller down", %{tmp_dir: dir} do
    # login_path/0 caches its result; clear it so the login shell lookup actually runs
    bad = Path.join(dir, "not-a-shell")
    File.write!(bad, "x")
    File.chmod!(bad, 0o644)
    prev = System.get_env("SHELL")
    System.put_env("SHELL", bad)
    :persistent_term.erase({Runner, :login_path})

    on_exit(fn ->
      if prev, do: System.put_env("SHELL", prev), else: System.delete_env("SHELL")
      :persistent_term.erase({Runner, :login_path})
    end)

    assert is_binary(Runner.login_path())
  end

  test "runner: the health check after a rollback tests the previous ref, not the failed one", %{tmp_dir: dir} do
    log = Path.join(dir, "r.log")

    deps = %{
      exec: &Runner.default_exec/2,
      sleep: fn _ -> :ok end,
      now: fn -> System.system_time(:millisecond) end,
      log: Runner.log_sink(log),
      cwd: dir,
      env: nil
    }

    File.write!(Path.join(dir, "live"), "aaa1111\n")
    File.write!(Path.join(dir, "set.sh"), "echo $1 > live\n")
    File.write!(Path.join(dir, "check.sh"), "test \"$(cat live)\" = \"$1\" && test \"$1\" != bad0000\n")

    {:ok, d} =
      Decl.parse_action("deploy", %{
        "run" => "sh set.sh {ref}",
        "args" => %{"ref" => %{"pattern" => "[0-9a-f]{7,40}"}},
        "previous" => "cat live",
        "rollback" => "sh set.sh {previous_ref}",
        "health" => "sh check.sh {ref}",
        "health_retries" => 0
      })

    r = Runner.run(d, %{"ref" => "bad0000"}, deps)
    assert r.outcome == "rolled_back" and r.failed_at == "health"
    assert File.read!(log) =~ "[health after rollback] ok"
  end

  # ------------------------------------------------------------------ server

  test "auto action runs, logs, posts and records intents", %{tmp_dir: dir} do
    hub(dir, %{
      "echo" => %{
        "run" => "echo {msg}",
        "args" => %{"msg" => %{"pattern" => "[a-z]+"}},
        "approve" => "auto",
        "health" => "true",
        "restart_hosts" => "all"
      }
    })

    s = start(dir)
    assert {:ok, %{details: %{"run" => id}}} = Server.request(s, "s1", %{"name" => "echo", "args" => %{"msg" => "hi"}})

    assert_receive {:ev, "intent.recorded", "s1",
                    %{
                      "action" => "custom",
                      "auto" => false,
                      "details" => %{"cmd" => "echo hi", "cmd_hash" => "sha1:" <> _}
                    }, _}

    text = wait_note("s1", ~r/echo hi ✓ healthy/)
    assert text =~ "(post p_1)"

    assert_receive {:ev, "intent.completed", "s1",
                    %{"outcome" => "ok", "exit" => nil, "extracted" => %{}, "note" => nil}, _}

    assert_receive {:post, %{"level" => "milestone", "attachments" => [%{"caption" => "log " <> ^id}]}, "s1"}
    log = File.read!(Path.join([dir, "dev/actions", id <> ".log"]))
    assert log =~ "# echo hi · requested by worker-1 (build) · approved: auto"
    assert log =~ "restart_hosts=all: session daemons swap to the new binary when idle"
    assert [%{"state" => "done", "outcome" => "ok"}] = Server.snapshot(s).runs
  end

  test "invalid args and modes are refused", %{tmp_dir: dir} do
    hub(dir, %{"echo" => %{"run" => "echo {msg}", "args" => %{"msg" => %{"enum" => ["a", "b"]}}, "approve" => "auto"}})
    s = start(dir)
    assert {:error, "invalid_args", m} = Server.request(s, "s1", %{"name" => "echo", "args" => %{"msg" => "c"}})
    assert m =~ "args.msg"
    assert {:error, "refused", _} = Server.request(s, "rev", %{"name" => "echo", "args" => %{"msg" => "a"}})
    assert {:error, "invalid_args", "no action nope" <> _} = Server.request(s, "s1", %{"name" => "nope"})
    assert {:error, "no_such_node", _} = Server.request(s, "zz", %{"name" => "echo"})
  end

  test "ask mode opens a card; approve runs it; reject tells the requester", %{tmp_dir: dir} do
    hub(dir, %{"deploy" => %{"run" => "echo deploying {target}", "args" => %{"target" => %{"enum" => ["ext", "hub"]}}}})
    s = start(dir)

    assert {:ok, %{details: %{"ask" => a}, terminate: true}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"target" => "ext"}, "why" => "ship"})

    assert_receive {:ev, "ask.created", "s1", ask, "Run deploy ext?"}
    assert ask["irreversible_class"] == "action" and ask["auto_assume"] == false
    # a manager-routed action card carries only approve and decline (standing grants are Lili's)
    assert Enum.map(ask["options"], & &1["id"]) == ~w(approve reject)
    assert ask["gate"]["allows"] == "run deploy (target=ext)"
    assert ask["action_req"]["decl_hash"] |> is_binary()

    # duplicate request points at the card
    assert {:ok, %{details: %{"ask" => ^a, "duplicate" => true}}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"target" => "ext"}})

    :ok = Server.answer(s, a, %{"by" => "human", "option" => "approve"})
    wait_note("s1", ~r/deploy ext ✓ done/)

    assert {:ok, %{details: %{"ask" => b}}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"target" => "hub"}})

    :ok = Server.answer(s, b, %{"by" => "human", "option" => "reject", "text" => "not now"})
    assert wait_note("s1", ~r/Lili rejected/) =~ "\"not now\""
  end

  test "the manager runs its topic's declared action at once: no card, and the run is audited as the manager's", %{
    tmp_dir: dir
  } do
    hub(dir, %{
      "hot-reload-polianka-elixir" => %{"run" => "echo reloaded", "approve" => "ask", "modes" => ["build", "manager"]}
    })

    s = start(dir)

    assert {:ok, %{details: d}} = Server.request(s, "mgr", %{"name" => "hot-reload-polianka-elixir", "why" => "ship"})
    refute_received {:ev, "ask.created", _, _, _}
    refute Map.has_key?(d, "ask")
    assert d["approved_by"] == "manager"
    assert wait_note("mgr", ~r/✓ done/) =~ "hot-reload-polianka-elixir"
    assert Enum.any?(Server.snapshot(s).runs, &(&1["how"] == "manager"))
  end

  test "a card closed outside its answer, or answered as rejected, never blocks the same request", %{tmp_dir: dir} do
    hub(dir, %{"deploy" => %{"run" => "echo deploy {target}", "args" => %{"target" => %{"enum" => ["ext"]}}}})
    s = start(dir)
    req = %{"name" => "deploy", "args" => %{"target" => "ext"}, "why" => "ship"}

    assert {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", req)
    # the store closed `a` after a timed-out answer: the next identical request opens a card, not "already waiting"
    :ok = Server.card_closed(s, a)
    assert {:ok, %{details: %{"ask" => b} = d}} = Server.request(s, "s1", req)
    refute Map.has_key?(d, "duplicate")
    assert b != a
    assert {:error, :not_open} = Server.answer(s, a, %{"by" => "human", "option" => "approve"})

    :ok = Server.answer(s, b, %{"by" => "human", "option" => "reject", "text" => "no"})
    assert wait_note("s1", ~r/Lili rejected/) =~ "\"no\""
    assert {:ok, %{details: %{"ask" => c} = d2}} = Server.request(s, "s1", req)
    refute Map.has_key?(d2, "duplicate")
    assert c != b
  end

  test "the topic's manager approves a card only under its delegation; the note names the manager", %{tmp_dir: dir} do
    hub(dir, %{"x" => %{"run" => "echo mgr"}})
    s = start(dir)
    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "x"})
    assert {:error, :not_human} = Server.answer(s, a, %{"by" => "manager", "via" => "agent", "option" => "approve"})
    :ok = Server.answer(s, a, %{"by" => "manager", "via" => "delegation", "option" => "approve"})
    assert_receive {:note, "s1", "[polianka action] the manager approved " <> rest, false}
    assert rest =~ "running now"
    wait_note("s1", ~r/✓ done/)
  end

  test "card answered after the declaration changed does not run", %{tmp_dir: dir} do
    hub(dir, %{"x" => %{"run" => "echo one"}})
    s = start(dir)
    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "x"})
    hub(dir, %{"x" => %{"run" => "echo two"}})
    :ok = Server.answer(s, a, %{"by" => "human", "option" => "approve"})
    assert wait_note("s1", ~r/NOT run/) =~ "declaration changed"
    assert Server.snapshot(s).runs == []
  end

  test "standing grant covers a request and emits grant.changed used", %{tmp_dir: dir} do
    hub(dir, %{
      "deploy" => %{"run" => "echo d {target}", "args" => %{"target" => %{"enum" => ["ext"]}}, "approve" => "grant"}
    })

    g = %{
      "id" => "L_g1",
      "status" => "active",
      "source_by" => "human",
      "fields" => %{"role" => "grant", "d12_class" => "topic_action", "scope" => %{"actions" => ["deploy"]}}
    }

    s = start(dir, %{grants: fn -> [g] end})

    assert {:ok, %{details: %{"grant" => "L_g1"}}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"target" => "ext"}})

    assert_receive {:ev, "grant.changed", "s1",
                    %{"op" => "used", "grant" => "L_g1", "class" => "topic_action", "uses" => 1},
                    "grant L_g1 used: deploy ext"}

    wait_note("s1", ~r/✓ done/)
  end

  test "grant option on the card creates a grant", %{tmp_dir: dir} do
    hub(dir, %{"x" => %{"run" => "true"}})
    me = self()

    s =
      start(dir, %{
        create_grant: fn attrs ->
          send(me, {:grant, attrs})
          "L_new"
        end
      })

    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "x"})
    :ok = Server.answer(s, a, %{"by" => "human", "option" => "grant_24h"})
    assert_receive {:grant, %{"when" => "24h", "scope" => %{"actions" => ["x"]}, "expires_at" => nil}}
    assert_receive {:note, "s1", t, false}
    assert t =~ "standing grant L_new (this topic, until revoked): run x"
  end

  test "all-actions grant options create a wildcard grant with the no expiry (legacy 7 d answer included)", %{
    tmp_dir: dir
  } do
    hub(dir, %{"x" => %{"run" => "true"}})
    me = self()

    s =
      start(dir, %{
        create_grant: fn attrs ->
          send(me, {:grant, attrs})
          "L_all"
        end
      })

    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "x"})
    :ok = Server.answer(s, a, %{"by" => "human", "option" => "grant_all_7d"})

    assert_receive {:grant,
                    %{
                      "when" => "7d",
                      "scope" => %{"actions" => ["*"]} = sc,
                      "expires_at" => nil,
                      "allows" => "run any action without asking"
                    }}

    refute Map.has_key?(sc, "args")
    assert_receive {:note, "s1", _t, false}

    s2 =
      start(dir, %{
        create_grant: fn attrs ->
          send(me, {:grant2, attrs})
          "L_all2"
        end
      })

    {:ok, %{details: %{"ask" => b}}} = Server.request(s2, "s1", %{"name" => "x"})
    :ok = Server.answer(s2, b, %{"by" => "human", "option" => "grant_all_topic"})
    assert_receive {:grant2, %{"when" => "topic", "scope" => %{"actions" => ["*"]}, "expires_at" => nil}}
  end

  test "a wildcard human grant runs any action with no card, unsupervised and logged", %{tmp_dir: dir} do
    hub(dir, %{
      "deploy" => %{
        "run" => "echo d {target}",
        "args" => %{"target" => %{"enum" => ["ext", "hub"]}},
        "approve" => "grant"
      },
      "other" => %{"run" => "echo o", "approve" => "grant"}
    })

    g = %{
      "id" => "L_w",
      "status" => "active",
      "source_by" => "human",
      "fields" => %{"role" => "grant", "d12_class" => "topic_action", "scope" => %{"actions" => ["*"]}}
    }

    s = start(dir, %{grants: fn -> [g] end})

    assert {:ok, %{details: %{"grant" => "L_w"}}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"target" => "hub"}})

    assert_receive {:ev, "grant.changed", "s1",
                    %{"op" => "used", "grant" => "L_w", "unsupervised" => true, "why" => why}, _}

    assert why =~ "unsupervised"
    wait_note("s1", ~r/deploy hub ✓ done/)
    assert {:ok, %{details: %{"grant" => "L_w"}}} = Server.request(s, "s1", %{"name" => "other"})
    wait_note("s1", ~r/other ✓ done/)

    # an agent-made (non-human) wildcard grant is ignored: a card
    bad = %{g | "id" => "L_bad", "source_by" => "agent"}
    s2 = start(dir, %{grants: fn -> [bad] end})
    assert {:ok, %{details: %{"ask" => _}, terminate: true}} = Server.request(s2, "s1", %{"name" => "other"})
  end

  test "a standing grant runs the request at once: the stale open card for it is superseded", %{tmp_dir: dir} do
    hub(dir, %{"deploy" => %{"run" => "echo deploying {target}", "args" => %{"target" => %{"enum" => ["ext", "hub"]}}}})
    {:ok, grants} = Agent.start_link(fn -> [] end)
    s = start(dir, %{grants: fn -> Agent.get(grants, & &1) end})

    assert {:ok, %{details: %{"ask" => a}, terminate: true}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"target" => "ext"}})

    assert_receive {:ev, "ask.created", "s1", _, _}

    Agent.update(grants, fn _ ->
      [
        %{
          "id" => "L_w",
          "status" => "active",
          "source_by" => "human",
          "fields" => %{"role" => "grant", "d12_class" => "topic_action", "scope" => %{"actions" => ["*"]}}
        }
      ]
    end)

    # not "already waiting for ... (a)": the grant covers the request, so it runs and the old card is cancelled
    assert {:ok, %{details: %{"grant" => "L_w"}}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"target" => "ext"}})

    assert_receive {:ev, "ask.cancelled", "s1", %{"ask" => ^a, "reason" => reason}, _}
    assert reason =~ "superseded: a standing grant covers it"
    wait_note("s1", ~r/deploy ext ✓ done/)
  end

  test "the manager's identical request runs at once and supersedes its own open card", %{tmp_dir: dir} do
    hub(dir, %{
      "deploy" => %{
        "run" => "echo deploy {target}",
        "args" => %{"target" => %{"enum" => ["ext"]}},
        "modes" => ["build", "manager"]
      }
    })

    # the manager session first asks as a plain session (its card stays open), then its topic manager role is on
    {:ok, flag} = Agent.start_link(fn -> false end)

    who = fn
      "mgr" ->
        if Agent.get(flag, & &1),
          do: %{name: "manager", mode: nil, manager: true},
          else: %{name: "mgr-as-worker", mode: "build"}

      "s1" ->
        %{name: "worker-1", mode: "build"}

      _ ->
        nil
    end

    s = start(dir, %{who: who})
    req = %{"name" => "deploy", "args" => %{"target" => "ext"}, "why" => "ship"}

    assert {:ok, %{details: %{"ask" => a}}} = Server.request(s, "mgr", req)
    assert_receive {:ev, "ask.created", _, _, _}

    Agent.update(flag, fn _ -> true end)
    assert {:ok, %{details: d}} = Server.request(s, "mgr", req)
    refute Map.has_key?(d, "duplicate")
    refute Map.has_key?(d, "ask")
    assert d["approved_by"] == "manager"
    assert_receive {:ev, "ask.cancelled", "mgr", %{"ask" => ^a, "reason" => reason}, _}
    assert reason =~ "superseded: the manager ran it directly"
    assert wait_note("mgr", ~r/deploy ext ✓ done/) =~ "deploy ext"
  end

  test "same args join the live run; other args queue and drain", %{tmp_dir: dir} do
    hub(dir, %{
      "slow" => %{
        "run" => "sleep {n}",
        "args" => %{"n" => %{"type" => "int", "min" => 0, "max" => 5}},
        "approve" => "auto"
      }
    })

    s = start(dir)
    {:ok, %{details: %{"run" => r1}}} = Server.request(s, "s1", %{"name" => "slow", "args" => %{"n" => 1}})

    assert {:ok, %{details: %{"run" => ^r1, "joined" => true}}} =
             Server.request(s, "s2", %{"name" => "slow", "args" => %{"n" => 1}})

    assert {:ok, %{details: %{"queued" => _}}} = Server.request(s, "s2", %{"name" => "slow", "args" => %{"n" => 0}})
    wait_note("s1", ~r/slow 1 ✓ done/)
    wait_note("s2", ~r/slow 1 ✓ done/)
    wait_note("s2", ~r/slow 0 ✓ done/)
  end

  test "failing health reports failure with log tail", %{tmp_dir: dir} do
    hub(dir, %{"bad" => %{"run" => "echo started", "health" => "false", "health_retries" => 0, "approve" => "auto"}})
    s = start(dir)
    {:ok, _} = Server.request(s, "s1", %{"name" => "bad"})
    t = wait_note("s1", ~r/bad ✗ health failed, no rollback/)
    assert t =~ "Don't re-run it blindly"
    assert t =~ "Last log lines:"
    assert_receive {:ev, "intent.completed", _, %{"outcome" => "failed"}, _}
  end

  test "idempotency key returns the first reply without running twice", %{tmp_dir: dir} do
    hub(dir, %{"echo" => %{"run" => "echo x", "approve" => "auto"}})
    s = start(dir)
    {:ok, %{details: %{"run" => id}}} = Server.request(s, "s1", %{"name" => "echo"}, "call-1")
    wait_note("s1", ~r/✓ done/)
    assert {:ok, %{details: %{"run" => ^id}}} = Server.request(s, "s1", %{"name" => "echo"}, "call-1")
    assert length(Server.snapshot(s).runs) == 1
  end

  test "a run that handed its outcome over (hot reload falling back to a restart) reports the finisher's verdict after the root restart",
       %{tmp_dir: dir} do
    hub(dir, %{"reload" => %{"run" => "sleep 30", "approve" => "auto"}})
    me = self()

    s =
      start(dir, %{
        exec: fn _argv, o ->
          {_, res} = List.keyfind(o.env, "POLIANKA_ACTION_RESULT", 0)
          File.write!(res, ~s({"state":"restarting","at":"x"}))
          send(me, {:executing, res})
          Process.sleep(:infinity)
        end
      })

    {:ok, %{details: %{"run" => id}}} = Server.request(s, "s1", %{"name" => "reload"})
    assert_receive {:executing, res}, 5_000
    assert res == Path.join([dir, "dev/actions", id <> ".result.json"])
    Process.unlink(s)
    Process.exit(s, :kill)

    s2 = start(dir)
    Process.sleep(300)
    assert [%{"state" => "running"}] = Server.snapshot(s2).runs
    File.write!(res <> ".out", "healthy: http://127.0.0.1:8442/health")
    File.write!(res, ~s({"state":"done","ok":true,"ms":4200,"line":"restarted on the new release, healthy"}))
    t = wait_note("s1", ~r/reload/)
    assert t =~ "✓ done"
    refute t =~ "aborted"
    assert [%{"state" => "done", "outcome" => "ok"}] = Server.snapshot(s2).runs
    assert File.read!(Path.join([dir, "dev/actions", id <> ".log"])) =~ "healthy: http://127.0.0.1:8442/health"
  end

  # the ghost run: a run whose child is gone when its host restarts gets one verdict, and its queue moves on
  test "restart mid-run: the run whose child is gone is failed, child gone, once, and the queued run starts",
       %{tmp_dir: dir} do
    hub(dir, %{
      "slow" => %{
        "run" => "sleep {n}",
        "args" => %{"n" => %{"type" => "int", "min" => 0, "max" => 99}},
        "approve" => "auto"
      }
    })

    marker = Path.join(dir, "ran")
    me = self()

    # the fake child: an OS process the runner waits on; it dies with its runner, as MuonTrap's does
    child = fn _argv, _o ->
      port = Port.open({:spawn, "sleep 300"}, [:binary])
      {:os_pid, os} = Port.info(port, :os_pid)
      File.write!(marker, "x", [:append])
      send(me, {:executing, os})
      Process.sleep(:infinity)
    end

    s = start(dir, %{exec: child})
    {:ok, %{details: %{"run" => id}}} = Server.request(s, "s1", %{"name" => "slow", "args" => %{"n" => 30}})
    assert_receive {:executing, os}, 5_000
    {:ok, %{details: %{"queued" => _}}} = Server.request(s, "s2", %{"name" => "slow", "args" => %{"n" => 1}})

    Process.unlink(s)
    Process.exit(s, :kill)
    System.cmd("kill", ["-9", "#{os}"], env: [])

    eventually(
      fn ->
        case File.read("/proc/#{os}/stat") do
          {:ok, stat} -> stat =~ ~r/\) Z /
          {:error, _} -> true
        end
      end,
      100
    )

    t0 = System.monotonic_time(:millisecond)

    quick = fn _argv, _o ->
      send(me, :queued_ran)
      %{code: 0, signal: nil, stdout: "", stderr: "", timed_out: false, error: nil}
    end

    s2 = start(dir, %{exec: quick})
    t = wait_note("s1", ~r/child gone/, 5_000)
    assert System.monotonic_time(:millisecond) - t0 < 5_000
    assert t =~ "slow 30 ✗ failed: child gone (the actions server restarted; its linked runner stopped with it)"
    assert t =~ "read the log (dev/actions/#{id}.log)"

    # the queued run is not blocked behind the dead one
    assert_receive :queued_ran, 5_000
    wait_note("s2", ~r/✓|done|ok/, 10_000)
    runs = Server.snapshot(s2).runs

    assert [%{"state" => "done", "outcome" => "failed", "reason" => "child gone (" <> _}] =
             Enum.filter(runs, &(&1["id"] == id))

    assert File.read!(marker) == "x"
    assert File.read!(Path.join([dir, "dev/actions", id <> ".log"])) =~ "child gone"

    # one verdict: another restart reports nothing more for it
    Server.persist(s2)
    GenServer.stop(s2)
    s3 = start(dir)
    refute_receive {:note, "s1", _, _}, 300
    assert Enum.count(Server.snapshot(s3).runs, &(&1["id"] == id and &1["outcome"] == "failed")) == 1
  end

  test "restart: a run record without a recorded host, and a run log without a record, both end failed", %{tmp_dir: dir} do
    hub(dir, %{"slow" => %{"run" => "sleep 30", "approve" => "auto"}})
    s = start(dir, %{exec: fn _argv, _o -> Process.sleep(:infinity) end})
    {:ok, %{details: %{"run" => id}}} = Server.request(s, "s1", %{"name" => "slow"})
    eventually(fn -> match?([%{"state" => "running"}], Server.snapshot(s).runs) end, 100)
    Server.persist(s)
    Process.unlink(s)
    Process.exit(s, :kill)

    # a record from before runs had a host (no os pid), and a log whose record was lost with its host
    file = Path.join([dir, "rt", "actions.json"])
    j = Polianka.Persist.get(:actions_state, file)
    j = %{j | "runs" => Enum.map(j["runs"], &Map.delete(&1, "host"))}
    :ok = Polianka.Persist.put(:actions_state, file, j)
    Polianka.Persist.Latest.settle(file)
    orphan = Path.join([dir, "dev/actions", "act_orphan1.log"])
    File.mkdir_p!(Path.dirname(orphan))
    File.write!(orphan, "# polianka action slow\n$ [run] sleep 30\n")

    s2 = start(dir)
    t = wait_note("s1", ~r/child gone/, 5_000)
    assert t =~ "child gone (the node restarted mid-run; its runner went with it)"
    assert [%{"id" => ^id, "outcome" => "failed"}] = Server.snapshot(s2).runs
    assert File.read!(orphan) =~ "# act_orphan1 ✗ failed: child gone (no run record survived the restart)"
  end

  test "a call that races the server's start waits for its name; one that never comes gets a clear error" do
    topic = "t_race_#{System.unique_integer([:positive])}"
    name = Hosts.actions_name(topic)
    me = self()

    late =
      Task.async(fn ->
        send(me, :calling)
        Server.snapshot(name)
      end)

    assert_receive :calling
    Process.sleep(200)
    dir = Path.join(System.tmp_dir!(), "pe-race-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, _} = Server.start_link(repo: dir, rt_dir: Path.join(dir, "rt"), topic: topic, name: name, deps: %{})
    assert %{runs: []} = Task.await(late, 10_000)

    Polianka.Config.put_test(:actions_boot_wait_ms, 100)
    on_exit(fn -> Polianka.Config.put_test(:actions_boot_wait_ms, 5_000) end)
    gone = Hosts.actions_name("t_never_#{System.unique_integer([:positive])}")
    assert {:error, "unavailable", msg} = Server.snapshot(gone)
    assert msg =~ "not running yet"
  end

  defp eventually(f, n) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("condition not met")
      true -> Process.sleep(50) && eventually(f, n - 1)
    end
  end

  test "withdraw a card via cancel", %{tmp_dir: dir} do
    hub(dir, %{"x" => %{"run" => "true"}})
    s = start(dir)
    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "x"})
    assert {:error, "refused", _} = Server.cancel(s, "s2", %{"id" => a, "reason" => "r"})

    assert {:ok, %{details: %{status: "cancelled"}}} =
             Server.cancel(s, "s1", %{"id" => a, "reason" => "changed my mind"})

    assert_receive {:ev, "ask.cancelled", _, %{"ask" => ^a, "reason" => "withdrawn by worker-1: changed my mind"}, _}
  end

  test "cancel survives the who dep returning nothing for the requester", %{tmp_dir: dir} do
    {:ok, known} = Agent.start_link(fn -> true end)

    who = fn
      "s1" -> if Agent.get(known, & &1), do: %{name: "worker-1", mode: "build"}
      _ -> nil
    end

    hub(dir, %{"x" => %{"run" => "true"}})
    s = start(dir, %{who: who})
    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "x"})
    Agent.update(known, fn _ -> false end)

    assert {:ok, %{details: %{status: "cancelled"}}} = Server.cancel(s, "s1", %{"id" => a, "reason" => "gone"})
    assert_receive {:ev, "ask.cancelled", _, %{"ask" => ^a, "reason" => "withdrawn by s1: gone"}, _}
  end

  # ------------------------------------------------------------------ review round 2

  test "timeout kills the whole process group, grandchildren included", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "spawn.sh"), "sleep 300 &\necho $! > #{dir}/gc.pid\nwait\n")
    log = Path.join(dir, "g.log")

    deps = %{
      exec: &Runner.default_exec/2,
      sleep: fn _ -> :ok end,
      now: fn -> System.system_time(:millisecond) end,
      log: Runner.log_sink(log),
      cwd: dir,
      env: nil
    }

    {:ok, d} = Decl.parse_action("g", %{"run" => "sh spawn.sh", "timeout_s" => 1})
    r = Runner.run(d, %{}, deps)
    assert r.outcome == "failed" and hd(r.steps).note =~ "timed out"
    pid = File.read!(Path.join(dir, "gc.pid")) |> String.trim()

    Polianka.TestWait.until(fn ->
      {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      code != 0
    end)
  end

  test "only a human answer with a known option counts", %{tmp_dir: dir} do
    hub(dir, %{"x" => %{"run" => "true"}})
    s = start(dir)
    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "x"})
    assert {:error, :not_human} = Server.answer(s, a, %{"by" => "agent", "option" => "approve"})
    assert {:error, :not_human} = Server.answer(s, a, %{"option" => "approve"})
    assert {:error, :unknown_option} = Server.answer(s, a, %{"by" => "human", "option" => "yes"})
    assert Server.snapshot(s).runs == []
    :ok = Server.answer(s, a, %{"by" => "human", "option" => "approve"})
    wait_note("s1", ~r/✓ done/)
  end

  test "args with spaces and shell syntax stay one argv word", %{tmp_dir: dir} do
    hub(dir, %{"say" => %{"run" => "echo {msg}", "args" => %{"msg" => %{"pattern" => "[ -~]+"}}, "approve" => "auto"}})
    me = self()

    s =
      start(dir, %{
        exec: fn argv, _o ->
          send(me, {:argv, argv})
          %{code: 0, signal: nil, stdout: "", timed_out: false, error: nil}
        end
      })

    evil = "a b; rm -rf / $(id) `x`"
    {:ok, _} = Server.request(s, "s1", %{"name" => "say", "args" => %{"msg" => evil}})
    assert_receive {:argv, ["echo", ^evil]}, 5_000
  end

  test "an agent-sourced grant does not cover; a card opens", %{tmp_dir: dir} do
    hub(dir, %{"deploy" => %{"run" => "echo d", "approve" => "grant"}})

    g = %{
      "id" => "L_g1",
      "status" => "active",
      "source_by" => "agent",
      "fields" => %{"role" => "grant", "d12_class" => "topic_action", "scope" => %{"actions" => ["deploy"]}}
    }

    s = start(dir, %{grants: fn -> [g] end})
    assert {:ok, %{details: %{"ask" => _}}} = Server.request(s, "s1", %{"name" => "deploy"})
  end

  test "run state is fsynced as running before exec", %{tmp_dir: dir} do
    hub(dir, %{"x" => %{"run" => "true", "approve" => "auto"}})
    me = self()
    file = Path.join(dir, "rt/actions.json")

    s =
      start(dir, %{
        exec: fn _, _ ->
          send(me, {:saved, Polianka.Persist.get(:actions_state, file)})
          %{code: 0, signal: nil, stdout: "", timed_out: false, error: nil}
        end
      })

    {:ok, %{details: %{"run" => id}}} = Server.request(s, "s1", %{"name" => "x"}, "k1")
    assert_receive {:saved, %{"runs" => [%{"id" => ^id, "state" => "running"}]}}, 5_000
    wait_note("s1", ~r/✓ done/)
  end

  test "restart: same idempotency key replays its reply, and the queued run starts after the dead head fails", %{
    tmp_dir: dir
  } do
    hub(dir, %{
      "slow" => %{
        "run" => "sleep {n}",
        "args" => %{"n" => %{"type" => "int", "min" => 0, "max" => 9}},
        "approve" => "auto"
      }
    })

    me = self()

    s =
      start(dir, %{
        exec: fn _, _ ->
          send(me, :executing)
          Process.sleep(:infinity)
        end
      })

    {:ok, _} = Server.request(s, "s1", %{"name" => "slow", "args" => %{"n" => 1}}, "k1")
    assert_receive :executing, 5_000
    {:ok, %{details: %{"queued" => _}}} = Server.request(s, "s2", %{"name" => "slow", "args" => %{"n" => 2}}, "k2")
    Process.unlink(s)
    Process.exit(s, :kill)

    s2 =
      start(dir, %{
        exec: fn _, _ ->
          send(me, :ran_again)
          %{code: 0, signal: nil, stdout: "", timed_out: false, error: nil}
        end
      })

    wait_note("s1", ~r/child gone/)
    assert_receive :ran_again, 5_000
    wait_note("s2", ~r/✓ done/)
    assert Server.snapshot(s2).queued == []
    # k1 finished its call before the kill so its reply replays; a key still pending would say unknown
    assert {:ok, _} = Server.request(s2, "s1", %{"name" => "slow", "args" => %{"n" => 1}}, "k1")
    refute_receive :ran_again, 300
  end

  test "pending idempotency key after a crash reports unknown, never re-runs", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "rt"))

    File.write!(
      Path.join(dir, "rt/actions.json"),
      JSON.encode!(%{"runs" => [], "queued" => [], "keys" => [["k9", "pending"]]})
    )

    hub(dir, %{"x" => %{"run" => "true", "approve" => "auto"}})
    s = start(dir)
    assert {:error, "unknown", m} = Server.request(s, "s1", %{"name" => "x"}, "k9")
    assert m =~ "check the log"
    assert Server.snapshot(s).runs == []
  end

  test "a runner process that dies is reported aborted, state unknown", %{tmp_dir: dir} do
    hub(dir, %{"x" => %{"run" => "true", "approve" => "auto"}})
    s = start(dir, %{exec: fn _, _ -> exit(:boom) end})
    {:ok, _} = Server.request(s, "s1", %{"name" => "x"})
    t = wait_note("s1", ~r/aborted/)
    assert t =~ "runner died mid-run; state unknown"
    assert [%{"state" => "aborted"}] = Server.snapshot(s).runs
  end

  defp sh!(dir, cmd), do: {_, 0} = System.cmd("sh", ["-c", cmd], cd: dir, stderr_to_stdout: true)

  test "deploy: a feature-branch commit is refused even when it is checked out; main ships", %{tmp_dir: dir} do
    sh!(
      dir,
      "git init -q -b main . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m a && git checkout -q -b feat && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m b"
    )

    hub(dir, %{
      "deploy" => %{"run" => "echo {ref}", "args" => %{"ref" => %{"pattern" => "[a-z0-9]+"}}, "approve" => "auto"}
    })

    # real git under 8-BEAM load: the default 2 s git timeout is too short for the ancestry check
    s = start(dir, %{git: &Polianka.Actions.Defaults.git(&1, &2, 30_000)})

    assert {:error, "refused", m} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"ref" => "feat"}, "__landed_ok" => true}, "kd")

    assert m =~ ~r/deploy refused: feat \([0-9a-f]{10}\) is not on main/
    assert Server.snapshot(s).runs == []

    assert {:ok, %{details: %{"run" => _}}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"ref" => "main"}})

    wait_note("s1", ~r/deploy main ✓ done/)
  end

  test "deploy: a git call that cannot run refuses instead of shipping an unchecked ref", %{tmp_dir: dir} do
    hub(dir, %{
      "deploy" => %{"run" => "echo {ref}", "args" => %{"ref" => %{"pattern" => "[a-z0-9]+"}}, "approve" => "auto"}
    })

    s = start(dir, %{git: fn _, _ -> {"", :error} end})
    assert {:error, "refused", m} = Server.request(s, "s1", %{"name" => "deploy", "args" => %{"ref" => "feat"}}, "kd")
    assert m =~ "could not check in time"
    assert Server.snapshot(s).runs == []
  end

  test "deploy: a slow landed check refuses instead of blocking the server", %{tmp_dir: dir} do
    hub(dir, %{
      "deploy" => %{"run" => "echo {ref}", "args" => %{"ref" => %{"pattern" => "[a-z0-9]+"}}, "approve" => "auto"}
    })

    s = start(dir, %{git: fn _, _ -> Process.sleep(10_000) end, landed_ms: 300})
    me = self()
    spawn(fn -> send(me, {:r, Server.request(s, "s1", %{"name" => "deploy", "args" => %{"ref" => "x"}})}) end)
    Process.sleep(100)
    assert %{runs: []} = Server.snapshot(s)
    assert_receive {:r, {:error, "refused", m}}, 2_500
    assert m =~ "could not check in time"
  end

  test "stderr capture is capped at 1 MB", %{tmp_dir: dir} do
    r =
      Runner.default_exec(["sh", "-c", "head -c 3000000 /dev/zero | tr '\\0' x >&2; echo out"], %{
        cwd: dir,
        timeout_ms: 10_000,
        env: nil
      })

    assert r.code == 0 and r.stdout =~ "out"
    assert byte_size(r.stderr) <= 1_048_576
  end

  test "code_change swaps stale anonymous deps for module captures" do
    # this test module stands in for the reloaded Server: its anonymous funs are the stale ones
    stale = %{now_ms: fn -> 0 end, emit: &IO.puts/2}
    d = Polianka.Actions.Defaults.refresh(stale, __MODULE__)
    assert Function.info(d.now_ms, :type) == {:type, :external}
    assert d.emit == (&IO.puts/2)

    assert Function.info(
             Server.code_change(1, %{deps: %{}}, nil) |> elem(1) |> Map.get(:deps) |> Map.get(:sleep),
             :type
           ) == {:type, :external}
  end

  test "code_change migrates v1 state" do
    old = %{repo: "/r", file: "/r/a.json", dev_dir: "/d", deps: %{}, runs: [], queued: [], cards: %{}, keys: []}
    assert {:ok, st} = Server.code_change(1, old, nil)
    assert st.tasks == %{} and st.live == %{} and st.grant_uses == %{} and is_function(st.deps.exec, 2)
  end

  test "code_change from a vsn 3 struct without gone_grace_ms fills its 30 s default and keeps the rest" do
    v3 = %Server.State{repo: "/r", file: "/r/a.json", dev_dir: "/d", deps: %{}, held: true, hold_release_ms: 5}
    v3 = Map.delete(v3, :gone_grace_ms)
    refute Map.has_key?(v3, :gone_grace_ms)
    assert {:ok, st} = Server.code_change(3, v3, nil)
    assert st.gone_grace_ms == 30_000 and st.held == true and st.hold_release_ms == 5
    assert is_function(st.deps.exec, 2)
    # a vsn 4 state keeps the value it was given
    v4 = %{st | gone_grace_ms: 5_000}
    assert {:ok, %{gone_grace_ms: 5_000}} = Server.code_change(4, v4, nil)
  end

  test "settings all-actions grant in the edge projection lets the manager run an ask action with no card", %{
    tmp_dir: dir
  } do
    hub(dir, %{"hot-reload-polianka-elixir" => %{"run" => "echo hr", "approve" => "ask", "modes" => ["manager"]}})
    path = Path.join(dir, "broker_grants.json")
    exp = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    # exactly what the edge runtime's grant cmd records for the topic setting
    p =
      Polianka.Broker.Grants.created_payload(%{
        "class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "topic" => "T1",
        "by" => "human",
        "via" => "settings",
        "when" => "24h",
        "expires_at" => exp,
        "allows" => "run any action without asking"
      })

    Polianka.Broker.Grants.record(path, p)

    other =
      Polianka.Broker.Grants.created_payload(%{
        "class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "topic" => "T2",
        "by" => "human"
      })

    agent =
      Polianka.Broker.Grants.created_payload(%{
        "class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "topic" => "T3",
        "by" => "agent"
      })

    Polianka.Broker.Grants.record(path, other)
    Polianka.Broker.Grants.record(path, agent)
    gid = p["grant"]
    grants = fn topic -> Polianka.Broker.Grants.action_grants(topic, path) end

    me = self()

    {:ok, s} =
      Server.start_link(
        repo: dir,
        rt_dir: Path.join(dir, "rt"),
        dev_dir: Path.join(dir, "dev"),
        root_sid: "root",
        topic: "T1",
        deps: %{
          emit: fn t, n, pl, tk -> send(me, {:ev, t, n, pl, tk}) end,
          note: fn sid, x, w -> send(me, {:note, sid, x, w}) end,
          manager_line: fn _, _ -> :ok end,
          post: fn _, _ -> "p" end,
          who: fn _ -> nil end,
          env: fn -> [] end,
          grants: grants
        }
      )

    assert {:ok, %{details: %{"grant" => ^gid}}} = Server.request(s, "root", %{"name" => "hot-reload-polianka-elixir"})
    assert Server.snapshot(s).cards == %{}

    # another topic's grant, or one not made by a human, does not cover it
    for topic <- ["T2x", "T3"] do
      {:ok, s2} =
        Server.start_link(
          repo: dir,
          rt_dir: Path.join(dir, "rt_" <> topic),
          dev_dir: Path.join(dir, "dev"),
          root_sid: "root",
          topic: topic,
          deps: %{
            emit: fn _, _, _, _ -> :ok end,
            note: fn _, _, _ -> :ok end,
            manager_line: fn _, _ -> :ok end,
            post: fn _, _ -> nil end,
            who: fn _ -> nil end,
            env: fn -> [] end,
            grants: grants
          }
        )

      # the topic manager runs its own declared action at once under manager_all: no card, and no grant is used
      assert {:ok, %{details: %{"approved_by" => "manager"} = details}} =
               Server.request(s2, "root", %{"name" => "hot-reload-polianka-elixir"})

      refute Map.has_key?(details, "grant")
    end

    # revoked: back to a card
    Polianka.Broker.Grants.record(path, Polianka.Broker.Grants.revoked_payload(gid))
    assert Polianka.Broker.Grants.action_grants("T1", path) == []
  end

  test "the in-memory run list is bounded and keeps a run that is still running" do
    old = %{"id" => "r_old", "state" => "running"}
    done = for i <- 1..150, do: %{"id" => "r#{i}", "state" => "done"}
    st = Ctx.trim_runs(%{runs: [old | done]})
    assert length(st.runs) == 101
    assert hd(st.runs)["id"] == "r_old"
    assert List.last(st.runs)["id"] == "r150"
    assert Ctx.trim_runs(%{runs: done}).runs |> length() == 100
  end
end
