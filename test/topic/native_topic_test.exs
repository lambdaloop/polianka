defmodule Polianka.Topic.NativeTest do
  use ExUnit.Case, async: false

  alias Polianka.Topic
  alias Polianka.Topic.Tables

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_native_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :native_topic_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    :ok
  end

  setup do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn edge, id, frame ->
      send(me, {:native, self(), edge, id, frame})

      receive do
        {:reply, r} -> r
      after
        2000 -> {:error, "no reply"}
      end
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)
    :ok
  end

  defp answered_broadcast(ask, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn ->
      left = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:events, evs} ->
          Enum.any?(
            evs,
            &match?(
              %{
                "type" => "ask.answered",
                "payload" => %{"ask" => ^ask, "answer" => %{"option" => "yes", "actor" => "human"}}
              },
              &1
            )
          )
      after
        left -> :timeout
      end
    end)
    |> Enum.find(&(&1 in [true, :timeout])) == true
  end

  defp create(name) do
    me = self()

    {:ok, r} =
      Topic.create(name,
        host: "edge-a",
        command: fn e, idem_key, cmd ->
          send(me, {:spawn, e, idem_key, cmd})
          {:ok, "pending"}
        end
      )

    r
  end

  test "create appends hello + manager and routes a manager spawn to the edge" do
    %{topic: t, manager: m} = create("My Native #{System.unique_integer([:positive])}")

    assert_receive {:spawn, "edge-a", "spawn:" <> ^m,
                    %{"op" => "spawn", "role" => "manager", "topic" => ^t, "session" => ^m}}

    {:ok, rows} = Topic.rows(t, "sessions")
    assert Enum.any?(rows, &(&1["id"] == m))
  end

  test "slim session rows leave out the big columns, row/3 reads one row, folds name their event types" do
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic_folds")
    %{topic: t, manager: m} = create("slim #{System.unique_integer([:positive])}")
    assert_receive {:folded, ^t, kinds} when is_list(kinds)
    assert Enum.all?(kinds, &is_binary/1)
    {:ok, [full | _]} = Topic.rows(t, "sessions")
    assert Map.has_key?(full, "effective_access")
    {:ok, slim} = Topic.slim_rows(t, "sessions")
    assert Enum.any?(slim, &(&1["id"] == m))
    for s <- slim, k <- ~w(effective_access access sandbox prompt), do: refute(Map.has_key?(s, k))
    {:ok, rows} = Topic.rows(t, "sessions")
    assert {:ok, Enum.find(rows, &(&1["id"] == m))} == Topic.row(t, "sessions", m)
    assert {:ok, nil} == Topic.row(t, "sessions", "nope")
  end

  test "table reads: fold-then-read equals the tables, visible at once, rebuilt on restart, no_topic when missing" do
    %{topic: t, manager: m} = create("ets #{System.unique_integer([:positive])}")
    {:ok, rows} = Topic.rows(t, "sessions")
    assert {:ok, rows} == Tables.rows(t, "sessions")
    {:ok, slim} = Topic.slim_rows(t, "sessions")
    assert {:ok, slim} == Tables.slim_rows(t, "sessions")
    assert {:ok, Enum.find(rows, &(&1["id"] == m))} == Topic.row(t, "sessions", m)
    # a fold is visible to the next read
    {:ok, _} = Topic.append(t, [%{"type" => "session.completed", "node" => m, "payload" => %{"outcome" => "done"}}])
    {:ok, rows2} = Topic.rows(t, "sessions")
    refute rows2 == rows
    assert {:ok, rows2} == Tables.rows(t, "sessions")
    # restart rebuilds the same rows from the checkpoint and the log
    old = Topic.whereis(t)
    :ok = GenServer.stop(old, :simulated_crash)
    for _ <- 1..50, Topic.whereis(t) in [nil, old], do: Process.sleep(20)
    assert {:ok, ^rows2} = Topic.rows(t, "sessions")
    assert Tables.ready?(t)
    assert {:error, :no_topic} = Topic.rows("t_never_started_#{System.unique_integer([:positive])}", "sessions")
  end

  test "native topic delivers commands over EdgeLink and records the result" do
    %{topic: t, manager: m} = create("routing #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"})
    assert c["status"] == "sent"
    assert_receive {:native, task, "edge-a", id, %{"op" => "kill", "node" => ^m, "topic" => ^t}}
    assert id == c["id"]
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, done} = Topic.await_command(t, c["id"], 2000)
    assert done["status"] == "ok"
  end

  test "an answer on a native topic marks the card answered, then reaches the edge; a second answer is refused" do
    %{topic: t, manager: m} = create("answer #{System.unique_integer([:positive])}")

    ask = %{
      "type" => "ask.created",
      "node" => m,
      "payload" => %{
        "id" => "a_rt1",
        "node" => m,
        "session" => m,
        "kind" => "question",
        "status" => "open",
        "takeaway" => "Go?",
        "options" => [%{"id" => "yes", "label" => "Yes"}, %{"id" => "no", "label" => "No"}]
      }
    }

    {:ok, _} = Topic.append(t, [ask])
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    assert {:error, {:invalid_option, _}} =
             Topic.command(t, %{
               "op" => "answer_ask",
               "node" => m,
               "args" => %{"ask" => "a_rt1", "option" => "maybe"},
               "actor" => "human"
             })

    {:ok, c} =
      Topic.command(t, %{
        "op" => "answer_ask",
        "node" => m,
        "args" => %{"ask" => "a_rt1", "option" => "yes"},
        "actor" => "human",
        "via" => "web"
      })

    # the answer may arrive batched with other broadcasts (follow catch-up), and slowly under load
    assert answered_broadcast("a_rt1", 5_000)
    {:ok, asks} = Topic.rows(t, "asks")
    assert %{"status" => "answered"} = Enum.find(asks, &(&1["id"] == "a_rt1"))

    assert_receive {:native, task, "edge-a", id,
                    %{"op" => "answer_ask", "args" => %{"ask" => "a_rt1", "ask_record" => rec}}}

    # the edge routes by the card's record (access/action cards go to the runtime handlers)
    assert %{"id" => "a_rt1", "session" => ^m, "kind" => "question"} = rec
    assert id == c["id"]
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)

    assert {:error, {:already_answered, "answered"}} =
             Topic.command(t, %{"op" => "answer_ask", "node" => m, "args" => %{"ask" => "a_rt1", "option" => "no"}})
  end

  defmodule FlakyStore do
    @moduledoc false
    # the real store, except that the next append carrying a command.created event fails when armed
    for {f, a} <- Polianka.EventStore.__info__(:functions), f != :append do
      args = Macro.generate_arguments(a, __MODULE__)
      def unquote(f)(unquote_splicing(args)), do: apply(Polianka.EventStore, unquote(f), unquote(args))
    end

    def append(name, topic, events, timeout) do
      if :persistent_term.get({__MODULE__, :fail}, false) and Enum.any?(events, &(&1["type"] == "command.created")) do
        :persistent_term.put({__MODULE__, :fail}, false)
        {:error, :boom}
      else
        Polianka.EventStore.append(name, topic, events, timeout)
      end
    end
  end

  test "B133: an answer whose command could not be logged is delivered when the same answer is sent again" do
    old = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(old, :store, FlakyStore))
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, old) end)
    %{topic: t, manager: m} = create("unlogged #{System.unique_integer([:positive])}")

    ask = %{
      "type" => "ask.created",
      "node" => m,
      "payload" => %{
        "id" => "a_ul",
        "node" => m,
        "session" => m,
        "kind" => "question",
        "status" => "open",
        "takeaway" => "Go?",
        "options" => [%{"id" => "yes", "label" => "Yes"}, %{"id" => "no", "label" => "No"}]
      }
    }

    {:ok, _} = Topic.append(t, [ask])
    cmd = %{"op" => "answer_ask", "node" => m, "args" => %{"ask" => "a_ul", "option" => "yes"}, "actor" => "human"}

    :persistent_term.put({FlakyStore, :fail}, true)
    assert {:error, {:store_unavailable, _}} = Topic.command(t, cmd)
    # the card is closed by now: this is what made a plain retry lose the answer
    {:ok, asks} = Topic.rows(t, "asks")
    assert %{"status" => "answered"} = Enum.find(asks, &(&1["id"] == "a_ul"))

    assert {:ok, c} = Topic.command(t, cmd)
    assert_receive {:native, task, "edge-a", id, %{"op" => "answer_ask", "args" => %{"ask" => "a_ul"}}}, 5_000
    assert id == c["id"]
    send(task, {:reply, {:ok, %{"accepted" => true}}})

    # the kept command is used once: a third try is refused as already answered
    assert {:error, {:already_answered, "answered"}} = Topic.command(t, cmd)
    :persistent_term.erase({FlakyStore, :fail})
  end

  test "TS asks.ts:199: answers are validated (free text off, review notes, question sets)" do
    %{topic: t, manager: m} = create("check #{System.unique_integer([:positive])}")

    mk = fn id, extra ->
      %{
        "type" => "ask.created",
        "node" => m,
        "payload" =>
          Map.merge(
            %{"id" => id, "node" => m, "session" => m, "kind" => "question", "status" => "open", "takeaway" => "?"},
            extra
          )
      }
    end

    {:ok, _} =
      Topic.append(t, [
        mk.("a_f", %{"options" => ["yes", "no"], "allow_free_text" => false}),
        mk.("a_r", %{"kind" => "review", "options" => ["accept", "edit", "reject"]}),
        mk.("a_q", %{"questions" => [%{"id" => "q1", "options" => ["x", "y"]}]})
      ])

    cmd = fn args -> Topic.command(t, %{"op" => "answer_ask", "node" => m, "args" => args, "actor" => "human"}) end
    assert {:error, {:invalid_answer, "option required" <> _}} = cmd.(%{"ask" => "a_f", "text" => "dunno"})
    assert {:error, {:invalid_answer, "edit/reject need a note"}} = cmd.(%{"ask" => "a_r", "option" => "reject"})

    assert {:error, {:invalid_answer, "answers.q1: option must be" <> _}} =
             cmd.(%{"ask" => "a_q", "answers" => %{"q1" => "z"}})

    assert {:error, {:invalid_answer, "answers: unknown question" <> _}} =
             cmd.(%{"ask" => "a_q", "answers" => %{"q9" => "x"}})
  end

  test "R45 intent_resolve records intent.completed (by human) before reaching the edge" do
    %{topic: t, manager: m} = create("intent #{System.unique_integer([:positive])}")

    {:ok, _} =
      Topic.append(t, [
        %{"type" => "intent.recorded", "node" => m, "payload" => %{"id" => "i_r1", "node" => m, "action" => "run"}}
      ])

    assert {:error, "unknown intent" <> _} =
             Topic.command(t, %{
               "op" => "intent_resolve",
               "args" => %{"intent" => "nope", "verdict" => "happened"},
               "actor" => "human"
             })

    {:ok, c} =
      Topic.command(t, %{
        "op" => "intent_resolve",
        "args" => %{"intent" => "i_r1", "verdict" => "did_not_happen", "note" => "n"},
        "actor" => "human"
      })

    {:ok, rows} = Topic.rows(t, "intents")
    assert %{"verdict" => "did_not_happen"} = Enum.find(rows, &(&1["id"] == "i_r1"))
    assert_receive {:native, task, "edge-a", id, %{"op" => "intent_resolve", "args" => %{"node" => ^m}}}
    assert id == c["id"]
    send(task, {:reply, {:ok, %{"accepted" => true}}})
  end

  test "R44 request_review spawns a reviewer and records the request" do
    %{topic: t, manager: m} = create("rev #{System.unique_integer([:positive])}")

    {:ok, _} =
      Topic.append(t, [
        %{
          "type" => "result.created",
          "node" => m,
          "payload" => %{"result" => %{"id" => "r_abcd1234", "claim" => "Loss drops fast", "key" => false, "node" => m}}
        }
      ])

    assert {:error, "unknown_result" <> _} =
             Topic.command(t, %{"op" => "request_review", "args" => %{"result" => "nope"}, "actor" => "human"})

    {:ok, _} = Topic.command(t, %{"op" => "request_review", "args" => %{"result" => "r_abcd1234"}, "actor" => "human"})

    assert_receive {:native, task, "edge-a", _,
                    %{
                      "op" => "spawn",
                      "role" => "reviewer",
                      "name" => "review-loss-drops-fast-1234",
                      "spawn" => %{"task" => "You are an independent REVIEWER" <> _}
                    }}

    send(task, {:reply, {:ok, %{"accepted" => true}}})

    assert {:error, "review_running" <> _} =
             Topic.command(t, %{"op" => "request_review", "args" => %{"result" => "r_abcd1234"}, "actor" => "human"})
  end

  test "edge refusal marks the command failed" do
    %{topic: t, manager: m} = create("refuse #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m})
    assert_receive {:native, task, _, _, _}
    send(task, {:reply, {:ok, %{"accepted" => false, "error" => "unknown_session"}}})
    {:ok, done} = Topic.await_command(t, c["id"], 2000)
    assert done["status"] == "failed" and done["error"] == "unknown_session"
  end

  test "an adopted (native) hello routes natively; a plain hello clears it" do
    t = "adopted-#{System.unique_integer([:positive])}"
    {:ok, pid} = Topic.ensure_started(t)

    ts = %{
      "type" => "topic.hello",
      "node" => "root",
      "payload" => %{"host" => "ws-host", "topic" => %{"id" => t, "root_session" => "root"}}
    }

    native = %{
      "type" => "topic.hello",
      "node" => "root",
      "payload" => %{
        "host" => "edge-b",
        "edge" => "edge-b",
        "native" => true,
        "topic" => %{"id" => t, "root_session" => "root"}
      }
    }

    {:ok, _} = Topic.append(t, [ts])
    assert :sys.get_state(pid).native == nil
    {:ok, _} = Topic.append(t, [native])
    assert %{native: "edge-b", host: "edge-b"} = :sys.get_state(pid)

    {:ok, c} =
      Topic.command(t, %{
        "op" => "rpc",
        "node" => "root",
        "args" => %{"rpc" => %{"type" => "prompt", "message" => "hi"}}
      })

    assert_receive {:native, task, "edge-b", id, %{"op" => "rpc", "node" => "root"}}
    assert id == c["id"]
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)
    # a plain hello clears the native route
    {:ok, _} = Topic.append(t, [ts])
    assert %{native: nil, host: "ws-host"} = :sys.get_state(pid)
    {:ok, _} = Topic.append(t, [native])
    # replay after a restart folds to the same state
    :ok = GenServer.stop(pid)
    {:ok, pid2} = Topic.ensure_started(t)
    assert pid2 != pid
    assert %{native: "edge-b"} = :sys.get_state(pid2)
  end

  test "info reports a native topic online while its edge's link is up (sidebar paused dots)" do
    core = :"edge_core_native_#{System.unique_integer([:positive])}"
    {:ok, _} = Polianka.EdgeLink.Core.start_link(name: core, store: :native_topic_store)
    Application.put_env(:polianka, :test_edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
    %{topic: t} = create("online #{System.unique_integer([:positive])}")
    pid = Topic.whereis(t)
    assert {:ok, %{online: false}} = GenServer.call(pid, :info)
    link = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, _} = Polianka.EdgeLink.Core.register("edge-a", link, core)
    assert {:ok, %{online: true}} = GenServer.call(pid, :info)
  end

  test "answering a spec gate ask on a native topic runs the gate action and delivers its text" do
    %{topic: t, manager: m} = create("gate #{System.unique_integer([:positive])}")
    dir = Path.join(System.tmp_dir!(), "pe_gate_#{System.unique_integer([:positive])}")
    rel = "dev/specs/widget.md"
    File.mkdir_p!(Path.join(dir, "dev/specs"))
    File.write!(Path.join(dir, rel), File.read!(Path.expand("../tools/files/good_spec.md", __DIR__)))
    on_exit(fn -> File.rm_rf(dir) end)

    hello = %{
      "type" => "topic.hello",
      "node" => m,
      "payload" => %{
        "host" => "edge-a",
        "native" => true,
        "topic" => %{"id" => t, "name" => t, "root_session" => m, "folder" => dir}
      }
    }

    {:ok, _} = Topic.append(t, [hello])

    ctx = %{session_id: m, topic: t, repo: dir, cwd: dir, emit: fn ty, n, p, k -> send(self(), {:ev, ty, n, p, k}) end}
    {:ok, _} = Polianka.Tools.Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    ask = receive_ask()
    {:ok, _} = Topic.append(t, [%{"type" => "ask.created", "node" => m, "payload" => ask}])

    {:ok, c} =
      Topic.command(t, %{
        "op" => "answer_ask",
        "node" => m,
        "args" => %{"ask" => ask["id"], "option" => "approve"},
        "actor" => "human",
        "via" => "web"
      })

    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask", "args" => %{"extra" => extra}}}, 5_000
    assert extra =~ "approved" or extra =~ "Approved"
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)
    assert Polianka.Tools.Files.get(ctx, rel)["state"] == "approved"
  end

  defmodule SlowAudit do
    def on_answer(folder, ask, ans) do
      send(:persistent_term.get(:slow_audit_test), {:audit_started, self(), folder, ask["id"], ans["option"]})

      receive do
        {:go, r} -> r
      end
    end
  end

  test "an audit answer runs git off the topic process and delivers its outcome afterwards (audit R5)" do
    %{topic: t, manager: m} = create("audit #{System.unique_integer([:positive])}")
    dir = Path.join(System.tmp_dir!(), "pe_audit_#{System.unique_integer([:positive])}_#{System.pid()}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    :persistent_term.put(:slow_audit_test, self())
    Application.put_env(:polianka, :test_audit_module, SlowAudit)
    on_exit(fn -> Application.delete_env(:polianka, :test_audit_module) end)

    hello = %{
      "type" => "topic.hello",
      "node" => m,
      "payload" => %{
        "host" => "edge-a",
        "native" => true,
        "topic" => %{"id" => t, "name" => t, "root_session" => m, "folder" => dir}
      }
    }

    {:ok, _} = Topic.append(t, [hello])

    ask =
      Polianka.Root.Audit.card(["a.ex"], [], "dev/guards/x.patch")
      |> Map.merge(%{"id" => "a_aud", "node" => m, "session" => m, "status" => "open"})

    {:ok, _} = Topic.append(t, [%{"type" => "ask.created", "node" => m, "payload" => ask}])

    {:ok, c} =
      Topic.command(t, %{
        "op" => "answer_ask",
        "node" => m,
        "args" => %{"ask" => "a_aud", "option" => "revert"},
        "actor" => "human",
        "via" => "web"
      })

    assert_receive {:audit_started, audit, ^dir, "a_aud", "revert"}, 5_000
    # the audit is still running: the topic answers other calls and nothing went to the edge yet
    assert {:ok, asks} = Topic.rows(t, "asks")
    assert %{"status" => "answered"} = Enum.find(asks, &(&1["id"] == "a_aud"))
    refute_received {:native, _, _, _, _}
    send(audit, {:go, %{"outcome" => "reverted", "deliver" => "Reverted a.ex"}})

    assert_receive {:native, task, "edge-a", id, %{"op" => "answer_ask", "args" => %{"extra" => "Reverted a.ex"}}},
                   5_000

    assert id == c["id"]
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)
  end

  test "a crashed audit task is reported and the answer still reaches the edge" do
    %{topic: t, manager: m} = create("audit crash #{System.unique_integer([:positive])}")
    dir = Path.join(System.tmp_dir!(), "pe_audit_#{System.unique_integer([:positive])}_#{System.pid()}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    :persistent_term.put(:slow_audit_test, self())
    Application.put_env(:polianka, :test_audit_module, SlowAudit)
    on_exit(fn -> Application.delete_env(:polianka, :test_audit_module) end)

    hello = %{
      "type" => "topic.hello",
      "node" => m,
      "payload" => %{
        "host" => "edge-a",
        "native" => true,
        "topic" => %{"id" => t, "name" => t, "root_session" => m, "folder" => dir}
      }
    }

    {:ok, _} = Topic.append(t, [hello])

    ask =
      Polianka.Root.Audit.card(["a.ex"], [], "dev/guards/x.patch")
      |> Map.merge(%{"id" => "a_aud2", "node" => m, "session" => m, "status" => "open"})

    {:ok, _} = Topic.append(t, [%{"type" => "ask.created", "node" => m, "payload" => ask}])

    {:ok, c} =
      Topic.command(t, %{
        "op" => "answer_ask",
        "node" => m,
        "args" => %{"ask" => "a_aud2", "option" => "revert"},
        "actor" => "human"
      })

    assert_receive {:audit_started, audit, _, "a_aud2", _}, 5_000

    ExUnit.CaptureLog.capture_log(fn ->
      Process.exit(audit, :boom)
      assert_receive {:native, task, "edge-a", _, %{"args" => %{"extra" => extra}}}, 5_000
      assert extra =~ "nothing was reverted"
      send(task, {:reply, {:ok, %{"accepted" => true}}})
    end)

    {:ok, _} = Topic.await_command(t, c["id"], 2000)
  end

  defp receive_ask do
    receive do
      {:ev, "ask.created", _, p, _} -> p
      {:ev, _, _, _, _} -> receive_ask()
    after
      1000 -> flunk("no ask")
    end
  end
end
