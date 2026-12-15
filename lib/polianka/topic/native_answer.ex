defmodule Polianka.Topic.NativeAnswer do
  @moduledoc """
  The hub's own handling of commands on a native topic (§7): an answer to a card is checked and recorded before
  the edge delivers the text, a result review, intent verdict, review request or recovery apply is recorded here,
  and a spec/fix gate or an audit action runs in the topic folder. Moved out of Polianka.Topic.Server; every
  function takes the server's state map.
  """
  require Logger

  alias Polianka.Asks.AnswerCheck
  alias Polianka.Commands.Queue
  alias Polianka.Topic.{CommandLog, Effects, Write}

  # TS asks.ts:199-221 answer validation (question sets, free text, review notes)
  defp checked(ask, args),
    do: AnswerCheck.check(ask, Map.drop(args, ["ask", "access", "model", "thinking", "sha", "ask_record"]))

  defp native_record(st, ask, aid, option, args, cmd) do
    ans =
      %{
        "option" => option && to_string(option),
        "text" => args["text"],
        "actor" => cmd["actor"] || "human",
        "via" => cmd["via"] || "web",
        "at" => Write.now_iso()
      }
      |> then(fn m -> if args["answers"], do: Map.put(m, "answers", args["answers"]), else: m end)

    ev =
      Write.build(
        st,
        %{type: "ask.answered", node: ask["node"] || cmd["node"], payload: %{"ask" => aid, "answer" => ans}},
        "hub"
      )

    case Write.do_append(st, [ev]) do
      {:ok, _, st} ->
        # records build lane D2 also writes the ask_answer request (a failure is an event; the answer goes on)
        st =
          case Polianka.Records.D2.record_answer(st.store_name, st.topic, aid, ans, cmd) do
            {:ok, _} -> st
            _ -> undelivered(st, cmd, "record_failed")
          end

        gate_answer(st, ask, ans, put_in(cmd, ["args", "ask_record"], ask_record(ask)))

      {:error, e, st} ->
        {:refused, {:store_unavailable, e}, st}
    end
  end

  @doc "On a native topic, check and record the answer a command carries before it goes to the edge."
  def native_answer(%{native: nil} = st, cmd), do: {:ok, st, cmd}
  def native_answer(st, cmd), do: answer(st, cmd)

  defp answer(st, %{"op" => "answer_ask", "args" => args} = cmd), do: answer_ask(st, cmd, args)
  defp answer(st, %{"op" => "review_result"} = cmd), do: review_result(st, cmd)
  defp answer(st, %{"op" => "intent_resolve", "args" => a} = cmd) when is_map(a), do: intent_resolve(st, cmd, a)
  defp answer(st, %{"op" => "request_review", "args" => a} = cmd) when is_map(a), do: request_review(st, cmd, a)
  defp answer(st, %{"op" => "recovery_apply", "args" => a} = cmd) when is_map(a), do: recovery_apply(st, cmd, a)
  defp answer(st, %{"op" => "spec_reopen", "args" => a} = cmd) when is_map(a), do: spec_reopen(st, cmd, a)
  defp answer(st, cmd), do: {:ok, st, cmd}

  # A TS root records ask.answered itself (asks.ts answer). On a native topic the hub owns the
  # card, so it checks the answer and records it before the edge delivers the text to the session.
  defp answer_ask(st, cmd, args) do
    aid = args["ask"]
    ask = aid && Enum.find(st.proj_mod.rows(st.proj, "asks"), &(&1["id"] == aid))

    # a build spec stays Lili's when the topic turned specs_to_manager off: refuse before recording
    if is_map(ask) and manager_spec?(ask, cmd) and not specs_on?(st) do
      {:refused, {:spec_needs_lili, "build specs stay Lili's in this topic"}, st}
    else
      answer_ask_open(st, cmd, args, ask)
    end
  end

  # The answer is recorded (and a spec/fix gate applied) before the command is logged. When logging the command then
  # fails, the answer stays recorded and the card is closed: a plain retry would be refused as already answered and
  # the text (with the gate's deliver text) would never reach the session. The prepared command is kept, in this
  # server process only, so the retry of the same answer is delivered once.
  @doc false
  def keep_if_unrecorded(%{"op" => "answer_ask", "args" => %{"ask" => aid}} = cmd, {:error, _} = failed)
      when is_binary(aid) do
    Process.put({:answer_unlogged, aid}, cmd)
    failed
  end

  def keep_if_unrecorded(_cmd, result), do: result

  # the retry of the same answer (same option and text) is delivered with the kept command's args
  defp unlogged_retry(aid, args) do
    with %{"args" => kept} <- Process.get({:answer_unlogged, aid}),
         true <-
           (kept["option"] || kept["answer"]) == (args["option"] || args["answer"]) and kept["text"] == args["text"] do
      Process.delete({:answer_unlogged, aid})
      kept
    else
      _ -> nil
    end
  end

  defp answer_ask_open(st, cmd, args, ask) do
    aid = args["ask"]
    option = args["option"] || args["answer"]

    cond do
      ask == nil ->
        {:ok, st, cmd}

      # approval.delegated closed the card for Lili; the delegated answer itself is still delivered
      delegated_pending?(ask, option) ->
        native_record(st, ask, aid, option, args, cmd)

      true ->
        case ask["status"] == "answered" && unlogged_retry(aid, args) do
          kept when is_map(kept) -> {:ok, st, Map.put(cmd, "args", kept)}
          _ -> answer_checked(st, cmd, args, ask, option)
        end
    end
  end

  defp delegated_pending?(ask, option) do
    ask["status"] == "answered" and is_map(ask["answer"]) and ask["answer"]["pending"] == true and
      to_string(option) == to_string(ask["answer"]["option"])
  end

  defp answer_checked(st, cmd, args, ask, option) do
    ids = AnswerCheck.option_ids(ask["options"])

    cond do
      ask["status"] != "open" ->
        redrive_or_refuse(st, cmd, ask, option)

      option != nil and ids != [] and to_string(option) not in ids ->
        {:refused, {:invalid_option, ids}, st}

      true ->
        case checked(ask, args) do
          {:error, why} -> {:refused, {:invalid_answer, why}, st}
          {:ok, extra} -> native_record(st, ask, args["ask"], option, Map.merge(args, extra), cmd)
        end
    end
  end

  # G43 (TS resultsrt.ts review): Lili's accept/reject on a result. The hub records
  # result.reviewed (+ the accepted ledger fact or its revert); the edge then delivers the notice.
  defp review_result(st, cmd) do
    case Polianka.Broker.ResultReview.review(cmd, &st.proj_mod.rows(st.proj, &1), Write.now_iso()) do
      {:error, why} ->
        {:refused, why, st}

      {:ok, evs, info} ->
        evs = Enum.map(evs, &Write.build(st, &1, "hub"))

        case Write.do_append(st, evs) do
          {:ok, _, st} ->
            args =
              Map.merge(cmd["args"] || %{}, %{"owner" => info.owner, "deliver" => info.deliver, "fact" => info.fact})

            {:ok, st, Map.put(cmd, "args", args)}

          {:error, e, st} ->
            {:refused, {:store_unavailable, e}, st}
        end
    end
  end

  # R45 (TS intents.ts resolveIntent): Lili's verdict on an intent; the edge then tells the owner
  defp intent_resolve(st, cmd, a) do
    id = a["intent"]
    v = a["verdict"]
    i = is_binary(id) && Enum.find(st.proj_mod.rows(st.proj, "intents"), &(&1["id"] == id))

    cond do
      v not in ~w(happened did_not_happen unknown) ->
        {:refused, "verdict: happened|did_not_happen|unknown", st}

      !i ->
        {:refused, "unknown intent #{inspect(id)}", st}

      true ->
        p = %{
          "intent" => id,
          "outcome" => i["outcome"] || "unknown",
          "verdict" => v,
          "by" => "human",
          "note" => a["note"],
          "why" => nil
        }

        case Write.do_append(st, [Write.build(st, %{type: "intent.completed", node: i["node"], payload: p}, "hub")]) do
          {:ok, _, st} -> {:ok, st, put_in(cmd, ["args", "node"], a["node"] || i["node"])}
          {:error, e, st} -> {:refused, {:store_unavailable, e}, st}
        end
    end
  end

  # R44 (TS resultsrt.ts requestReview): a native topic turns request_review into a fresh
  # reviewer spawn (research, thinking high) and records the request on the result card.
  defp request_review(st, cmd, a) do
    rows = &st.proj_mod.rows(st.proj, &1)
    r = is_binary(a["result"]) && Enum.find(rows.("results"), &(&1["id"] == a["result"]))
    reqs = if r, do: dec_list(r["review_requests"]), else: []

    cond do
      !r ->
        {:refused, "unknown_result", st}

      Enum.any?(reqs, &(&1["state"] == "running")) ->
        {:refused, "review_running", st}

      true ->
        launch_review(st, cmd, a, r, reqs)
    end
  end

  defp launch_review(st, cmd, a, r, reqs) do
    rows = &st.proj_mod.rows(st.proj, &1)
    root = Enum.find(rows.("sessions"), &(&1["depth"] in [0, "0"] or &1["parent"] in [nil, ""]))
    name = review_name(r)
    sid = "s_" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))
    req = review_req(cmd["id"] || sid, sid, a)
    evs = review_events(st, r, root, name, sid, reqs ++ [req])

    case Write.do_append(st, evs) do
      {:ok, _, st} ->
        {:ok, st, Map.merge(cmd, %{"op" => "spawn", "wire" => review_wire(r, root, name, sid, a)})}

      {:error, e, st} ->
        {:refused, {:store_unavailable, e}, st}
    end
  end

  defp review_req(cid, sid, a) do
    %{
      "id" => cid,
      "reviewer" => sid,
      "model" => a["model"],
      "thinking" => "high",
      "at" => Write.now_iso(),
      "state" => "running"
    }
  end

  defp review_events(st, r, root, name, sid, reqs) do
    [
      Write.build(
        st,
        %{
          type: "session.spawned",
          node: sid,
          payload: %{
            "session" => %{
              "id" => sid,
              "name" => name,
              "parent" => root && root["id"],
              "depth" => 1,
              "kind" => "jcode",
              "status" => "starting",
              "role" => "reviewer",
              "mode" => "research"
            }
          }
        },
        "hub"
      ),
      Write.build(
        st,
        %{
          type: "result.updated",
          node: r["node"],
          payload: %{"result" => r["id"], "patch" => %{"review_requests" => reqs}},
          takeaway: "review requested for #{r["id"]}"
        },
        "hub"
      )
    ]
  end

  defp review_wire(r, root, name, sid, a) do
    %{
      "session" => sid,
      "name" => name,
      "role" => "reviewer",
      "mode" => "research",
      "thinking" => "high",
      "model" => a["model"],
      "parent" => root && root["id"],
      "spawn" => %{"task" => review_task(r, name, a), "context" => "fresh", "mode" => "research"}
    }
  end

  # row 101 (TS root.ts recovery_apply): the recovery checklist "Apply now" re-runs the commit of an
  # approved fix whose commit was interrupted; the hub owns the fix module on a native topic
  defp recovery_apply(st, cmd, a) do
    folder = Effects.topic_folder(st)

    cond do
      a["kind"] != "fix" ->
        {:refused, {:not_supported, "recovery_apply kind #{inspect(a["kind"])}"}, st}

      not is_binary(folder) ->
        {:refused, {:refused, "the topic has no folder"}, st}

      true ->
        {r, evs} =
          run_files(st, folder, a["node"] || cmd["node"], fn ctx ->
            Polianka.Tools.Files.apply_approved(ctx, a["ref"])
          end)

        st =
          case evs != [] && Write.do_append(st, evs) do
            {:ok, _, st} ->
              st

            {:error, e, st} ->
              Logger.warning("topic #{st.topic}: recovery_apply events not recorded: #{inspect(e)}")
              st

            _ ->
              st
          end

        case r do
          {:ok, sha} -> {:done, st, cmd, %{"commit" => sha}}
          {:error, d} -> {:refused, {:refused, d}, st}
        end
    end
  end

  # Undo of a spec approval: the spec goes back to Lili (SpecReopen); the builder is told to hold.
  defp spec_reopen(st, cmd, a) do
    folder = Effects.topic_folder(st)
    owner = a["node"] || cmd["node"]
    rel = a["spec_path"]

    cond do
      not is_binary(folder) ->
        {:refused, {:refused, "the topic has no folder"}, st}

      not is_binary(rel) ->
        {:refused, {:refused, "spec_reopen needs spec_path"}, st}

      true ->
        reopen_spec(st, cmd, owner, folder, rel, a["ask"])
    end
  end

  defp reopen_spec(st, cmd, owner, folder, rel, ask) do
    {r, evs} =
      run_files(st, folder, owner, fn ctx ->
        Polianka.Tools.Files.SpecReopen.reopen(Map.put(ctx, :specs_to_manager, specs_on?(st)), rel, ask)
      end)

    st = record_events(st, evs)

    case r do
      {:ok, new_id} ->
        Polianka.Bg.start(
          "topic #{st.topic} hold_builder",
          {Polianka.Tools.Hub.SpecDelegation, :hold_builder, [st.proj, st.topic, owner, new_id, rel, Write.now_iso()]}
        )

        {:done, st, cmd, %{"ask" => new_id}}

      {:error, d} ->
        {:refused, {:refused, d}, st}
    end
  end

  defp record_events(st, []), do: st

  defp record_events(st, evs) do
    case Write.do_append(st, evs) do
      {:ok, _, st} ->
        st

      {:error, e, st} ->
        Logger.warning("topic #{st.topic}: spec_reopen events not recorded: #{inspect(e)}")
        st
    end
  end

  defp run_files(st, folder, session, fun) do
    key = {__MODULE__, :gate_events}
    Process.put(key, [])

    ctx = %{
      session_id: session,
      topic: st.topic,
      cwd: folder,
      repo: folder,
      present: fn -> true end,
      emit: fn type, node, payload, take -> Process.put(key, [{type, node, payload, take} | Process.get(key, [])]) end
    }

    r =
      try do
        fun.(ctx)
      rescue
        e -> {:error, "recovery action failed: #{Exception.message(e)}"}
      end

    evs =
      for {type, node, payload, take} <- Enum.reverse(Process.delete(key) || []),
          do: Write.build(st, %{type: type, node: node, payload: payload, takeaway: take}, "hub")

    {r, evs}
  end

  defp dec_list(l) when is_list(l), do: l

  defp dec_list(s) when is_binary(s) and s != "",
    do:
      (case JSON.decode(s) do
         {:ok, l} when is_list(l) -> l
         _ -> []
       end)

  defp dec_list(_), do: []

  defp review_name(r) do
    base =
      r["series"] ||
        to_string(r["claim"])
        |> String.downcase()
        |> String.replace(~r/[^a-z0-9 ]/, "")
        |> String.split()
        |> Enum.take(3)
        |> Enum.join("-")

    base = if base in [nil, ""], do: "result", else: base

    String.replace(String.slice("review-" <> base, 0, 34), ~r/-+$/, "") <>
      "-" <> String.downcase(String.slice(r["id"], -4, 4))
  end

  defp review_task(r, name, a) do
    Enum.join(
      [
        "You are an independent REVIEWER for one result card. You did not produce it; its author cannot see your work.",
        "Result #{r["id"]}: \"#{r["claim"]}\"  (key=#{r["key"]}, by session #{r["node"]})",
        "Focus from Lili: #{a["focus"] || "none"}",
        "",
        "Task: decide whether the claim follows from the evidence.",
        "1. Check each part of the claim against the artifacts. Open the files yourself; do not trust captions.",
        "2. Where cheap (< ~10 min compute), recompute key numbers or re-run the command in dev/sessions/#{name}/. You run read-only except dev/sessions/#{name}/ and /tmp. Never submit large jobs.",
        "3. Look for the usual failures: wrong split/data, cherry-picked examples, metric on the wrong subset, numbers that don't match the table, comparisons across different conditions.",
        "4. Write dev/sessions/#{name}/report.json: {\"schema\":\"polianka.review_report/1\",\"result\":\"#{r["id"]}\",\"verdict\":\"pass|pass_with_notes|fail\",\"reproduced\":\"yes|partial|no|not_attempted\",\"items\":[...],\"summary\":\"one line\"}. Every item cites evidence.",
        "5. Then end your turn. Do not post result cards or ask Lili questions. Your verdict is advisory; Lili decides."
      ],
      "\n"
    )
  end

  # A spec/fix gate ask (TS root.ts moduleAnswer): the file module acts on the answer in the
  # topic folder; its events (build.gate, post.created, a ledger agreement) are recorded here
  # and its `deliver` text rides on the command (args "extra") to the session with the answer.
  defp gate_answer(st, ask, ans, cmd) do
    mod = get_in(ask, ["gate", "module"])
    folder = gate_folder(st, ask)

    if Polianka.Root.Audit.audit(ask) != nil and is_binary(folder) do
      # git runs in a task after the command is recorded (start_audit); never inline here
      {:ok, %{st | audit_next: {folder, ask, ans}}, cmd}
    else
      gate_module_answer(st, ask, ans, cmd, mod, folder)
    end
  end

  def start_audit(st, cmd, {folder, ask, ans}) do
    audit = Polianka.Config.get(:test_audit_module)
    t = Task.Supervisor.async_nolink(Polianka.Tasks, audit, :on_answer, [folder, ask, ans])
    %{st | audit_tasks: Map.put(st.audit_tasks, t.ref, cmd)}
  end

  defp audit_done(st, cmd, r) do
    deliver = (is_map(r) && r["deliver"]) || ""
    cmd = if deliver == "", do: cmd, else: put_in(cmd, ["args", "extra"], deliver)
    if st.native, do: CommandLog.send_native(st, cmd)
    st
  end

  defp gate_module_answer(st, ask, ans, cmd, mod, folder) do
    if mod in ["spec", "fix"] and is_binary(folder) do
      {r, evs} = run_gate(st, folder, mod, ask, ans)
      evs = evs ++ agreement_events(st, r, ask)

      st =
        case evs != [] && Write.do_append(st, evs) do
          {:ok, _, st} ->
            st

          {:error, e, st} ->
            Logger.warning("topic #{st.topic}: gate events not recorded: #{inspect(e)}")
            st

          _ ->
            st
        end

      deliver = r["deliver"] || ""
      cmd = if deliver == "", do: cmd, else: put_in(cmd, ["args", "extra"], deliver)
      {:ok, st, cmd}
    else
      if mod in ["spec", "fix"], do: gate_failed(st, ask, cmd, mod), else: {:ok, st, cmd}
    end
  end

  # the folder the gate was filed from (spec_ops records it on the gate), else the topic row's folder, else its owner's
  defp gate_folder(st, ask) do
    case get_in(ask, ["gate", "repo"]) do
      f when is_binary(f) and f != "" -> f
      _ -> Effects.topic_folder(st) || owner_folder(st)
    end
  end

  # the topic row's folder, else the folder the topic's owner row names (TopicLink.Catalog, "cwd")
  defp owner_folder(st) do
    case Polianka.TopicLink.Catalog.get(st.store_name, st.topic) do
      %{"cwd" => f} when is_binary(f) and f != "" -> f
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("topic #{st.topic}: owner folder lookup failed: #{inspect(e)}")
      nil
  end

  # a spec/fix gate that cannot run (no folder anywhere) still answers the session: the deliver text says why and the
  # event names the reason
  defp gate_failed(st, ask, cmd, mod) do
    ev =
      Write.build(
        st,
        %{
          type: "build.gate_failed",
          node: ask["node"] || cmd["node"],
          payload: %{"ask" => ask["id"], "module" => mod, "reason" => "no_folder"}
        },
        "hub"
      )

    st =
      case Write.do_append(st, [ev]) do
        {:ok, _, st} ->
          st

        {:error, e, st} ->
          Logger.warning("topic #{st.topic}: gate failure not recorded: #{inspect(e)}")
          st
      end

    deliver =
      "#{String.capitalize(mod)} approval could not be applied: the topic has no folder. Ask the manager to set the folder."

    {:ok, st, put_in(cmd, ["args", "extra"], deliver)}
  end

  @doc "A spec or fix gate card: its `gate.module` is spec or fix (`ask` is the card or its `ask_record`)."
  def spec_gate_ask?(ask), do: is_map(ask) and get_in(ask, ["gate", "module"]) in ["spec", "fix"]

  @doc "An answer to an ask card of any kind: its text must reach the asking session, so the queue holds it."
  def answer?(%{"op" => "answer_ask"}), do: true
  def answer?(_), do: false

  # the notice to the asking session that its answer did not reach the topic: an rpc follow-up keyed by the ask,
  # held through noproc like the answer (CommandLog.queue_opts). It is not an answer, so a dead notice gets no notice.
  def notice?(%{"op" => "rpc", "idem_key" => "answer-undelivered:" <> _}), do: true
  def notice?(_), do: false

  def notice_key(ask), do: "answer-undelivered:" <> to_string(ask)

  def notice_text(ask, option, status) do
    "The answer to ask #{ask} (option #{option}) did not reach you (#{status}). The card is closed. " <>
      "Ask the manager if you still need that answer."
  end

  @doc "An answer command for a spec or fix card: its approval must reach the filing session."
  def spec_answer?(%{"op" => "answer_ask", "args" => %{"ask_record" => rec}}), do: spec_gate_ask?(rec)
  def spec_answer?(_), do: false

  @doc """
  An answer the queue gave up on (`dead`, `expired`) or whose record write failed: `spec.answer_undelivered` for a spec
  or fix card, `ask.answer_undelivered` for any other card, so the card does not close silently.
  """
  def undelivered(st, cmd, reason) do
    type = if spec_answer?(cmd), do: "spec.answer_undelivered", else: "ask.answer_undelivered"

    ev =
      Write.build(
        st,
        %{
          type: type,
          node: cmd["node"],
          payload: %{
            "ask" => get_in(cmd, ["args", "ask"]),
            "cmd" => cmd["id"],
            "reason" => reason,
            "error" => cmd["error"]
          }
        },
        "hub"
      )

    case Write.do_append(st, [ev]) do
      {:ok, _, st} ->
        st

      {:error, e, st} ->
        Logger.warning("topic #{st.topic}: spec answer undelivered event not recorded: #{inspect(e)}")
        st
    end
  end

  @doc """
  The receipt of an answer the edge took: `ask.answer_delivered`. Its event id is the command's, so a second result for the
  same command (a resend after a restart) writes no second receipt.
  """
  def delivered(st, cmd), do: receipt(st, cmd, "ask.answer_delivered", "e_deliv_" <> cmd["id"], %{})

  @doc "An answer still waiting past the stall mark with no receipt: `ask.answer_stalled`, once per command."
  def stalled(st, cmd, waited_ms) do
    receipt(st, cmd, "ask.answer_stalled", "e_stall_" <> cmd["id"], %{
      "status" => cmd["status"],
      "waited_ms" => waited_ms,
      "queue" => queue_state(st.topic, cmd["id"])
    })
  end

  def redriven(st, cmd, waited_ms, n) do
    extra = %{"status" => cmd["status"], "waited_ms" => waited_ms, "redrive" => n}
    receipt(st, cmd, "ask.answer_redriven", "e_redrive_#{cmd["id"]}_#{n}", extra)
  end

  # where the command is when it stalls: the queue process, whether it holds it, and what it holds or runs
  defp queue_state(topic, id) do
    items = Queue.snapshot(topic)

    %{
      "queue_pid" => is_pid(Queue.whereis(topic)),
      "holds_command" => Enum.any?(items, &(&1[:id] == id)),
      "items" => length(items),
      "held" => Enum.count(items, &(&1[:held] == true)),
      "ids" => items |> Enum.map(& &1[:id]) |> Enum.take(5),
      "mine" => items |> Enum.find(&(&1[:id] == id)) |> stringify()
    }
  catch
    kind, why -> %{"error" => inspect({kind, why})}
  end

  defp stringify(nil), do: nil
  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp receipt(st, cmd, type, id, extra) do
    payload =
      Map.merge(
        %{"ask" => get_in(cmd, ["args", "ask"]), "cmd" => cmd["id"], "option" => get_in(cmd, ["args", "option"])},
        extra
      )

    case Write.do_append(st, [Write.build(st, %{id: id, type: type, node: cmd["node"], payload: payload}, "hub")]) do
      {:ok, _, st} ->
        st

      {:error, e, st} ->
        Logger.warning("topic #{st.topic}: #{type} not recorded for #{cmd["id"]}: #{inspect(e)}")
        st
    end
  end

  # a second approve of a spec card whose answer is not receipted yet: the same answer command goes out again (the edge
  # dedupes by its id), so its notice is not lost. Any other repeat is refused as already answered.
  # a second approve of a delegated spec answer re-sends the notice instead of refusing it. An answer still in flight
  # is re-sent under its own id (the edge dedupes by it); one that died, expired or failed, with no delivered answer for
  # the same option, is re-issued as a new answer command carrying the same args (the notice text included)
  defp redrive_or_refuse(st, cmd, ask, option) do
    mine =
      Enum.filter(Map.values(st.commands), fn c ->
        c["op"] == "answer_ask" and get_in(c, ["args", "ask"]) == ask["id"] and spec_answer?(c) and
          to_string(get_in(c, ["args", "option"])) == to_string(option)
      end)

    in_flight = Enum.find(mine, &(&1["status"] in ["queued", "sent"]))
    delivered? = Enum.any?(mine, &(&1["status"] == "ok"))
    lost = Enum.find(mine, &(&1["status"] in ["dead", "expired", "failed"]))

    cond do
      in_flight ->
        CommandLog.send_native(st, in_flight)
        {:refused, {:notice_resent, in_flight["id"]}, st}

      lost != nil and not delivered? ->
        {:ok, st, Map.put(cmd, "args", lost["args"])}

      true ->
        {:refused, {:already_answered, ask["status"]}, st}
    end
  end

  defp manager_spec?(ask, cmd),
    do:
      (ask["irreversible_class"] == "build_spec" or Polianka.Projection.Inbox.fast_spec?(ask)) and
        cmd["actor"] == "manager" and cmd["via"] == "delegation"

  # the topic's specs_to_manager setting: on unless the topic's settings turn it off
  defp specs_on?(st) do
    row = Enum.find(st.proj_mod.rows(st.proj, "topics"), &(&1["id"] == st.topic))
    Polianka.Tools.Hub.SpecDelegation.specs_to_manager?(row && row["settings"])
  end

  defp run_gate(st, folder, mod, ask, ans) do
    key = {__MODULE__, :gate_events}
    Process.put(key, [])
    ans = Map.put(ans, "specs_to_manager", specs_on?(st))

    ctx = %{
      session_id: ask["session"] || ask["node"],
      topic: st.topic,
      cwd: folder,
      repo: folder,
      present: fn -> true end,
      emit: fn type, node, payload, take -> Process.put(key, [{type, node, payload, take} | Process.get(key, [])]) end
    }

    r =
      try do
        case mod do
          "spec" -> Polianka.Tools.Files.on_spec_answered(ctx, ask, ans)
          "fix" -> Polianka.Tools.Files.on_fix_answered(ctx, ask, ans)
        end
      rescue
        e -> %{"outcome" => "failed", "deliver" => "(#{mod} action failed: #{Exception.message(e)})"}
      end

    evs =
      for {type, node, payload, take} <- Enum.reverse(Process.delete(key) || []),
          do: Write.build(st, %{type: type, node: node, payload: payload, takeaway: take}, "hub")

    {r, evs}
  end

  defp agreement_events(st, %{"agreement" => a}, ask) when is_map(a) do
    entry = %{
      "id" => "L" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      "type" => "agreement",
      "text" => a["text"],
      "tags" => a["tags"] || [],
      "links" => Enum.map(List.wrap(a["links"]), &%{"kind" => "ref", "ref" => &1}),
      "pinned" => true,
      "fields" => a["meta"] || %{},
      "source" => a["source"],
      "supersedes" => a["supersedes"],
      "status" => "active",
      "by" => a["by"],
      "created_at" => Write.now_iso(),
      "ask" => ask["id"]
    }

    [
      Write.build(
        st,
        %{
          type: "ledger.appended",
          node: ask["node"],
          payload: %{"kind" => "entry", "entry" => entry},
          takeaway: "agreement: #{a["text"]}"
        },
        "hub"
      )
    ]
  end

  defp agreement_events(_st, _r, _ask), do: []

  @doc "An audit answer task replied (audit R5): git ran off the topic process, the command goes to the edge now."
  def audit_reply(st, ref, r) do
    case Map.pop(st.audit_tasks, ref) do
      {nil, _} ->
        {:noreply, st}

      {cmd, rest} ->
        Process.demonitor(ref, [:flush])
        {:noreply, audit_done(%{st | audit_tasks: rest}, cmd, r)}
    end
  end

  def audit_down(st, ref, why) do
    {cmd, rest} = Map.pop(st.audit_tasks, ref)
    Logger.error("topic #{st.topic}: audit answer task crashed: #{inspect(why, limit: 20)}")
    r = %{"outcome" => "failed", "deliver" => "(audit action failed: #{inspect(why, limit: 5)}; nothing was reverted)"}
    audit_done(%{st | audit_tasks: rest}, cmd, r)
  end

  # the edge routes answers by the card's class (access/action go to runtime handlers, not as text)
  @doc false
  def ask_record(ask) when is_map(ask),
    do: Map.take(ask, ~w(id session node irreversible_class access action action_req gate audit kind takeaway options))
end
