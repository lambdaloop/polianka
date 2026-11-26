defmodule PoliankaWeb.Actions do
  @moduledoc """
  Write side of the LiveView hub (docs/phase3.md, lane L3d). Each action maps to a topic command
  (same ops/args as the Python hub's web handlers) and returns `{:ok, command_id} | {:error, reason}`.
  Commands are recorded with `actor: "human"`, `via: "web"`. `idem:` dedups retried clicks.

  Errors: `:not_found`, `:offline_node` (non-queueable op while the node is offline), `:timeout`, `{:bad_arg, msg}`.
  """
  alias Polianka.Topic
  alias PoliankaWeb.Read
  alias PoliankaWeb.Actions.{Access, Grants}

  @type cmd_result :: {:ok, String.t()} | {:error, term}

  @doc "Send text. `mode:` :send (prompt, steers when streaming) | :steer | :follow_up. A completed session is reopened with the text."
  @spec send(String.t(), String.t(), keyword) :: cmd_result
  def send(nid, text, opts \\ []) when is_binary(text) do
    with {:ok, s} <- Read.node(nid, opts) do
      cond do
        String.trim(text) == "" ->
          {:error, {:bad_arg, "empty message"}}

        # Lili 11-24: talking to a ✔ session reopens it (session.reopened) and runs the message
        s["status"] == "complete" ->
          cmd(s["topic"], nid, "reopen_session", %{"node" => nid, "text" => text}, opts)

        true ->
          type =
            case Keyword.get(opts, :mode, :send) do
              :send -> "prompt"
              :steer -> "steer"
              :follow_up -> "follow_up"
            end

          rpc = %{"type" => type, "message" => text}
          rpc = if type == "prompt", do: Map.put(rpc, "streamingBehavior", "steer"), else: rpc
          cmd(s["topic"], nid, "rpc", %{"rpc" => rpc}, opts)
      end
    end
  end

  @spec abort(String.t(), keyword) :: cmd_result
  def abort(nid, opts \\ []), do: node_cmd(nid, "rpc", %{"rpc" => %{"type" => "abort"}}, opts)

  @doc "Answer an ask. `answer`: option string, `%{\"text\" => ..}`, `%{\"option\" => ..}` or `%{\"answers\" => ..}`. Needs `topic:` or `node:` opt."
  @spec answer_ask(String.t(), term, keyword) :: cmd_result
  def answer_ask(aid, answer, opts \\ []) do
    with {:ok, ask} <- Read.ask(aid, opts) do
      args =
        case answer do
          %{} = m -> m |> Map.take(["option", "text", "answers", "access", "model", "thinking", "sha"]) |> Map.reject(fn {_, v} -> v in [nil, ""] end)
          s when is_binary(s) ->
            # TS: a typed answer that names no option is free text only when the card allows it
            case option_id(opts_of(ask), s) do
              nil -> if opts_of(ask) != [] and ask["allow_free_text"] in [false, 0], do: %{"option" => s}, else: %{"text" => s}
              id -> %{"option" => id}
            end
        end

      args = wrap_question_set(ask, args)
      access? = to_string(ask["irreversible_class"]) == "access"
      args = if args["option"] != "edit" or not access?, do: Map.delete(args, "access"), else: args
      args = if args["access"], do: Map.put(args, "access", Access.arg(args["access"])), else: args

      cond do
        ask["status"] != "open" -> {:error, :not_open}
        Map.drop(args, ["sha"]) == %{} -> {:error, {:bad_arg, "option or text required"}}
        Map.has_key?(args, "access") and args["access"] == nil -> {:error, {:bad_arg, "access must be an Access object"}}
        access? and args["option"] == "edit" and args["access"] == nil -> {:error, {:bad_arg, "option edit needs the edited access"}}
        match?({:error, _}, Polianka.Asks.AnswerCheck.check(ask, Map.drop(args, ["access", "model", "thinking", "sha"]))) ->
          {:error, e} = Polianka.Asks.AnswerCheck.check(ask, Map.drop(args, ["access", "model", "thinking", "sha"]))
          {:error, {:bad_arg, e}}

        true ->
          # the broker's verdict wins: if it refused (expired, unknown, no edge), the card stays open
          case broker_answer(ask, aid, args, opts) do
            {:error, e} -> {:error, {:broker, e}}
            _ -> cmd(ask["topic"] || opts[:topic], ask["node"], "answer_ask", Map.put(args, "ask", aid), opts)
          end
      end
    end
  end

  # a broker card (hub_run_approved): once | topic24 approve the run, deny drops it; the
  # broker's ask id is the idempotency key, so a repeated answer never runs it twice. The broker
  # lives on the session's edge: called directly when it runs in this node, else sent to that
  # edge as an EdgeLink command (`broker_answer`, idem `broker:<ask>`).
  defp broker_answer(ask, aid, args, opts) do
    ask = Map.put_new(ask, "id", aid)

    if Polianka.Broker.Glue.broker_ask?(ask) and args["option"] do
      server = opts[:broker] || Polianka.Broker
      approver = opts[:approver] || "lili"

      if Polianka.Locality.local?(server, cross: true) do
        Polianka.Broker.Glue.answer(server, aid, approver, args["option"])
      else
        remote_answer(ask, aid, args, approver, opts)
      end
    end
  end

  defp remote_answer(ask, aid, args, approver, opts) do
    alias Polianka.EdgeLink.{Core, Hub}
    sid = ask["session"] || ask["node"]
    edge = opts[:edge] || ask["edge"] || safe(fn -> Core.owner(sid, opts[:edge_core] || Hub.core()) end)
    core = opts[:edge_core] || Hub.core(edge)

    if is_binary(edge) do
      c = %{"op" => "broker_answer", "ask" => aid, "option" => args["option"], "approver" => approver, "session" => sid}
      safe(fn -> Core.command(edge, "broker:" <> aid, c, opts[:ttl_ms] || 24 * 3600 * 1000, core) end)
    else
      {:error, :no_edge}
    end
  end

  # Options are plain strings or %{"id", "label"} maps (access, action and start cards):
  # a button may send either the id or the label; the root expects the id.
  # A question-set ask (`questions`) takes `answers: %{qid => ..}`. The card's single answer box and its
  # option buttons send a bare option/text, which AnswerCheck refuses ("answers: {q1: ..} required for a
  # question set"). A one-question set is that answer for its only question; a bigger set needs `answers`.
  defp wrap_question_set(ask, args) do
    qs = ask["questions"] |> then(&if(is_binary(&1), do: (case JSON.decode(&1) do {:ok, l} -> l; _ -> [] end), else: &1)) |> List.wrap()

    case qs do
      [%{} = q] when not is_map_key(args, "answers") and (is_map_key(args, "option") or is_map_key(args, "text")) ->
        qopts = case q["options"] do l when is_list(l) -> l; _ -> [] end
        {opt, text} = {args["option"], args["text"]}
        opt = if opt, do: option_id(qopts, to_string(opt)) || opt
        a = if q["multi"] in [true, 1], do: %{"options" => List.wrap(opt), "text" => text}, else: %{"option" => opt, "text" => text}
        a = Map.reject(a, fn {_, v} -> v in [nil, []] end)
        args |> Map.drop(["option", "text"]) |> Map.put("answers", %{to_string(q["id"]) => a})

      _ ->
        args
    end
  end

  defp opts_of(ask) do
    case ask["options"] do
      b when is_binary(b) -> (case JSON.decode(b) do {:ok, l} when is_list(l) -> l; _ -> [] end)
      l when is_list(l) -> l
      _ -> []
    end
  end

  defp option_id(opts, s) do
    Enum.find_value(opts, fn
      o when is_binary(o) -> if o == s, do: o
      %{"id" => id} = o when is_binary(id) -> if id == s or o["label"] == s, do: id
      _ -> nil
    end)
  end

  @doc "Switch model (`\"provider/id\"`, nil keeps it) and/or thinking effort (nil keeps it)."
  @spec set_model(String.t(), String.t() | nil, String.t() | nil, keyword) :: cmd_result
  def set_model(nid, model, effort, opts \\ []) do
    rpc =
      case {model, effort} do
        {nil, nil} ->
          nil

        {nil, lvl} ->
          %{"type" => "set_thinking_level", "level" => lvl}

        {m, lvl} ->
          {prov, id} =
            case String.split(m, "/", parts: 2) do
              [p, i] -> {p, i}
              [i] -> {nil, i}
            end

          %{"type" => "set_model", "provider" => prov, "modelId" => id}
          |> then(&if lvl, do: Map.put(&1, "level", lvl), else: &1)
      end

    if rpc, do: node_cmd(nid, "rpc", %{"rpc" => rpc}, opts), else: {:error, {:bad_arg, "nothing to set"}}
  end

  @doc "Complete a session. opts: `outcome:`, `when:` \"now\" | \"after_turn\" (default), `children:` \"complete\" | \"keep\"."
  @spec complete(String.t(), keyword) :: cmd_result
  def complete(nid, opts \\ []) do
    args =
      %{"node" => nid, "when" => opts[:when] || "after_turn", "children" => opts[:children] || "complete"}
      |> then(&if opts[:outcome], do: Map.put(&1, "outcome", opts[:outcome]), else: &1)

    node_cmd(nid, "complete_session", args, opts)
  end

  @doc "Adopt a manager proposal (`pr_...`). Needs `topic:` opt."
  @spec adopt(String.t(), keyword) :: cmd_result
  def adopt(pid, opts \\ []), do: root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "adopted"}, opts)

  @spec resume(String.t(), keyword) :: cmd_result
  def resume(nid, opts \\ []) do
    args = %{"node" => nid, "reason" => opts[:reason] || "manual"}
    args = if(opts[:idle], do: Map.put(args, "idle", true), else: args)
    with {:ok, tid} <- Read.topic_of(nid, Read.timeout(opts)),
         {:ok, id} <- cmd(tid, nid, "resume", args, opts),
         do: await_resume(tid, id, Keyword.get(opts, :resume_wait_ms, 45_000))
  end

  @doc false
  # an explicit resume answers with its first start: a failed start is "resume failed: <reason>"
  def await_resume(tid, id, t) do
    case safe(fn -> Polianka.Commands.await(tid, id, t) end) do
      {:ok, %{"status" => s} = c} when s in ["failed", "error", "rejected"] -> {:error, resume_error(c["error"])}
      {:ok, %{"data" => %{"accepted" => false} = d}} -> {:error, resume_error(d["error"])}
      _ -> {:ok, id}
    end
  end

  defp resume_error(e) do
    e = if is_binary(e), do: e, else: inspect(e)
    if String.starts_with?(e, "resume failed"), do: e, else: "resume failed: " <> e
  end

  @spec kill(String.t(), keyword) :: cmd_result
  def kill(nid, opts \\ []), do: node_cmd(nid, "kill", %{"node" => nid}, opts)

  @spec reopen(String.t(), keyword) :: cmd_result
  def reopen(nid, opts \\ []) do
    args = if t = opts[:text], do: %{"node" => nid, "text" => t}, else: %{"node" => nid}
    node_cmd(nid, "reopen_session", args, opts)
  end

  @doc "Reject a manager proposal. Needs `topic:` opt."
  @spec reject_proposal(String.t(), keyword) :: cmd_result
  def reject_proposal(pid, opts \\ []),
    do: root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "rejected"}, opts)

  @doc "Defer a manager proposal. Needs `topic:` opt."
  @spec defer_proposal(String.t(), keyword) :: cmd_result
  def defer_proposal(pid, opts \\ []),
    do: root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "deferred"}, opts)

  @archivable ~w(complete stopped)

  @doc """
  Archive a session (handled by the hub, like the TS hub's D53 archive_session): only complete or
  stopped sessions, never the manager. Returns `{:ok, %{"node" => nid, "archived" => true}}`.
  """
  @spec archive(String.t(), keyword) :: {:ok, map} | {:error, term}
  def archive(nid, opts \\ []), do: set_archived(nid, true, opts)

  @spec unarchive(String.t(), keyword) :: {:ok, map} | {:error, term}
  def unarchive(nid, opts \\ []), do: set_archived(nid, false, opts)

  defp set_archived(nid, on, opts) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Read.topic_of(nid, t),
         {:ok, rows} <- Read.table(tid, "sessions", opts),
         %{} = s <- Enum.find(rows, &(&1["id"] == nid)) || {:error, :not_found},
         :ok <- archivable(s, on) do
      archived? = s["archived_at"] not in [nil, ""]

      if on != archived? do
        type = if on, do: "session.archived", else: "session.unarchived"
        word = if on, do: "archived", else: "unarchived"

        ev = %{
          "type" => type,
          "node" => nid,
          "takeaway" => "session #{s["name"] || nid} #{word}",
          "payload" => %{"node" => nid, "topic" => tid, "actor" => "human", "via" => "web"}
        }

        case safe(fn -> Topic.append(tid, [ev], t) end) do
          {:ok, _} -> {:ok, %{"node" => nid, "archived" => on}}
          {:error, e} -> {:error, e}
          other -> {:error, other}
        end
      else
        {:ok, %{"node" => nid, "archived" => on}}
      end
    end
  end

  defp archivable(_s, false), do: :ok
  defp archivable(%{"is_root" => r}, true) when r in [true, 1], do: {:error, :manager_cannot_archive}
  defp archivable(%{"status" => st}, true) when st in @archivable, do: :ok
  defp archivable(_, true), do: {:error, :live_session}

  @doc """
  Permanently delete an archived session's hub data and its archived descendants (row 68, TS archive.py
  delete_session): never the manager, never a live session, only after it was archived. Appends one
  `session.deleted`; workstation files (session file, dev/sessions/<name>) are never touched.
  Returns `{:ok, %{"node" => nid, "deleted" => true, "sessions" => ids, "topic" => tid}}`.
  """
  @spec delete_session(String.t(), keyword) :: {:ok, map} | {:error, term}
  def delete_session(nid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Read.topic_of(nid, t),
         {:ok, rows} <- Read.table(tid, "sessions", opts),
         %{} = s <- Enum.find(rows, &(&1["id"] == nid)) || {:error, :not_found},
         :ok <- deletable(s) do
      ids = [nid | archived_descendants(rows, nid)]

      ev = %{
        "type" => "session.deleted",
        "node" => nid,
        "takeaway" => "session #{s["name"] || nid} deleted",
        "payload" => %{"node" => nid, "topic" => tid, "sessions" => ids, "name" => s["name"], "actor" => "human", "via" => "web"}
      }

      case safe(fn -> Topic.append(tid, [ev], t) end) do
        {:ok, _} ->
          {:ok, %{"node" => nid, "deleted" => true, "sessions" => ids, "topic" => tid}}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  defp deletable(%{"is_root" => r}) when r in [true, 1], do: {:error, :manager_cannot_delete}
  defp deletable(%{"archived_at" => a}) when a in [nil, ""], do: {:error, :not_archived}
  defp deletable(%{"status" => st}) when st in @archivable, do: :ok
  defp deletable(_), do: {:error, :live_session}

  defp archived_descendants(rows, nid) do
    kids = Enum.group_by(rows, & &1["parent"])

    Stream.unfold([nid], fn
      [] -> nil
      [h | t] ->
        ks = for k <- Map.get(kids, h, []), k["archived_at"] not in [nil, ""], k["is_root"] not in [true, 1], do: k["id"]
        {ks, ks ++ t}
    end)
    |> Enum.flat_map(& &1)
    |> Enum.uniq()
  end

  @doc """
  Latest recovery briefing of topic `tid` (row 101, TS watches latest_briefing): the payload of the newest
  `recovery.briefing` plus `event_id`, `ts`, `takeaway`; session items get `name` and `status_now`.
  `{:ok, nil}` when the topic never recovered.
  """
  @spec recovery_latest(String.t(), keyword) :: {:ok, map | nil} | {:error, term}
  def recovery_latest(tid, opts \\ []) do
    with {:ok, ev} <- latest_event(tid, "recovery.briefing") do
      case ev do
        nil -> {:ok, nil}
        ev ->
          sessions = case Read.table(tid, "sessions", opts) do {:ok, l} -> Map.new(l, &{&1["id"], &1}); _ -> %{} end
          p = if is_map(ev["payload"]), do: ev["payload"], else: %{}

          items =
            for it <- List.wrap(p["items"]), is_map(it) do
              if it["kind"] == "session" do
                s = sessions[it["id"]]
                Map.merge(it, %{"name" => (s && s["name"]) || it["id"], "status_now" => s && s["status"]})
              else
                it
              end
            end

          {:ok, p |> Map.merge(%{"event_id" => ev["id"], "ts" => ev["ts"], "takeaway" => ev["takeaway"]}) |> then(&if(p["items"], do: Map.put(&1, "items", items), else: &1))}
      end
    end
  end

  defp latest_event(tid, type) do
    case Polianka.Config.get(:recovery_latest_event) do
      f when is_function(f, 2) -> f.(tid, type)
      _ ->
        alias Polianka.EventStore.{Reader, Sql}
        cols = Enum.join(Sql.event_cols(), ", ")
        sql = "SELECT #{cols} FROM events WHERE topic = ?1 AND type = ?2 ORDER BY rowid DESC LIMIT 1"

        try do
          case Reader.q(Polianka.Topic.store_name(), sql, [tid, type], 5_000) do
            {:ok, [r | _]} -> {:ok, Reader.decode(r)}
            {:ok, []} -> {:ok, nil}
            e -> e
          end
        catch
          _, e -> {:error, inspect(e)}
        end
    end
  end

  @doc """
  One recovery checklist row (TS recovery_row): `"resume"`, `"resume_idle"` or `"kill"` session `nid`.
  Nothing acts without a tap.
  """
  @spec recovery_row(String.t(), String.t(), keyword) :: cmd_result
  def recovery_row(nid, action, opts \\ [])
  def recovery_row(nid, "resume", opts), do: node_cmd(nid, "resume", %{"node" => nid, "reason" => "recovery"}, opts)
  def recovery_row(nid, "resume_idle", opts), do: node_cmd(nid, "resume", %{"node" => nid, "reason" => "recovery", "idle" => true}, opts)
  def recovery_row(nid, "kill", opts), do: node_cmd(nid, "kill", %{"node" => nid}, opts)
  def recovery_row(_, _, _), do: {:error, {:bad_arg, "action: resume|resume_idle|kill"}}

  @doc """
  Recovery checklist "Apply now" (TS recovery_apply): re-run the commit of an approved fix whose commit
  was interrupted. Only `kind` `"fix"`; goes to `node:` opt or the topic's manager.
  """
  @spec recovery_apply(String.t(), String.t(), String.t(), keyword) :: cmd_result
  def recovery_apply(tid, kind, ref, opts \\ [])

  def recovery_apply(tid, "fix", ref, opts) when is_binary(tid) and is_binary(ref) and ref != "" do
    with {:ok, node} <- (if is_binary(opts[:node]), do: {:ok, opts[:node]}, else: root_of(tid, opts)),
         do: cmd(tid, node, "recovery_apply", %{"node" => node, "kind" => "fix", "ref" => ref}, opts)
  end

  def recovery_apply(_, _, _, _), do: {:error, {:bad_arg, "kind must be fix, with a ref"}}

  @doc "Reject a result. Needs `topic:` opt."
  @spec reject_result(String.t(), String.t() | nil, keyword) :: cmd_result
  def reject_result(rid, reason, opts \\ []),
    do: root_cmd(opts[:topic], "review_result", %{"result" => rid, "status" => "rejected", "note" => reason}, opts)

  @doc "Confirm a ledger entry. Needs `topic:` opt."
  @spec confirm_ledger(String.t(), keyword) :: cmd_result
  def confirm_ledger(eid, opts \\ []),
    do:
      root_cmd(opts[:topic], "ledger", %{"op" => "append", "entry" => %{"kind" => "status", "target" => eid, "op" => "confirm"}}, opts)

  @doc "Check a watch now. Needs `topic:` opt; addressed to the watch owner (else root)."
  @spec check_watch(String.t(), keyword) :: cmd_result
  def check_watch(wid, opts \\ []) do
    tid = opts[:topic]

    with true <- is_binary(tid) || {:error, {:bad_arg, "topic: required"}},
         {:ok, ws} <- Read.table(tid, "watches", opts),
         {:ok, root} <- root_of(tid, opts) do
      owner = Enum.find_value(ws, &(&1["id"] == wid && &1["owner"])) || root
      cmd(tid, owner, "watch_ctl", %{"watch" => wid, "op" => "check_now"}, opts)
    end
  end

  @doc false
  # used by Read.models/2: rpc get_available_models to the session itself (TS answers a jcode child from its own host,
  # a pi child from the root registry), else the root; waits for the answer. A done command carries it under "data".
  def list_models(tid, refresh, t, node \\ nil) do
    rpc = if refresh, do: %{"type" => "get_available_models", "refresh" => true}, else: %{"type" => "get_available_models"}
    sent = if is_binary(node), do: cmd(tid, node, "rpc", %{"rpc" => rpc}, timeout: t), else: root_cmd(tid, "rpc", %{"rpc" => rpc}, timeout: t)

    with {:ok, id} <- sent do
      case safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        {:ok, %{"status" => s} = c} when s in ["ok", "applied"] -> {:ok, catalog_of(c["data"]) || catalog_of(c["result"]) || []}
        {:ok, %{"status" => s} = c} when s in ["queued", "sent", "pending", nil] -> {:error, c["error"] || :no_answer}
        {:ok, %{} = c} -> {:error, c["error"] || c["status"]}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  defp catalog_of(%{"models" => l}) when is_list(l), do: l
  defp catalog_of(%{"data" => d}), do: catalog_of(d)
  defp catalog_of(%{"result" => d}), do: catalog_of(d)
  defp catalog_of(_), do: nil


  # ------------------------------------------------------------------ jobs dialog A: job_tail / job_stop
  # Host contract (polianka TS host, jcode-host.ts run()): node rpc {type: "job_tail", id, lines} answers
  # {lines: [..]} or {text}; {type: "job_stop", id} stops a bg task (SIGTERM) or a swarm worker (cancel).
  # An older host answers "unsupported host_cmd job_tail": the sheet then shows the job's last line.

  @tail_max_bytes 256 * 1024

  @doc """
  The tail of one job's output (`job` = `Read.Jobs.job/2` map, `nid` = its session), at most `lines` lines:
  a readable `log_path` is read here; otherwise the owner's host is asked (rpc job_tail, bg tasks and swarm
  workers); a watch without a log falls back to its last check digest.
  `{:ok, %{lines: [String.t()], source: "file" | "host" | "last check"}}` or `{:error, why}`.
  """
  def job_tail(nid, job, lines \\ 40, opts \\ []) do
    path = job["log_path"]
    # bug review MED: only a log inside the owning session's folders is read from the hub FS
    real = is_binary(path) and path != "" and readable_log(nid, path, opts)

    cond do
      is_binary(real) and File.regular?(real) ->
        {:ok, %{lines: tail_file(real, lines), source: "file"}}

      job["kind"] in ["bg", "worker"] ->
        host_tail(nid, job["jid"], lines, opts)

      true ->
        digest = get_in(job, ["row", "last_digest"])

        if is_binary(digest) and digest != "",
          do: {:ok, %{lines: digest |> String.split("\n") |> Enum.take(-lines), source: "last check"}},
          else: {:error, :no_output}
    end
  end

  defp readable_log(nid, path, opts) do
    scope_of = Keyword.get(opts, :scope_of, &Polianka.Edge.Runtime.HostDeps.scope_of/1)

    sc =
      try do
        scope_of.(nid)
      catch
        _, _ -> nil
      end

    # the scope lookup answers {:ok, scope} or {:error, why}: an unknown scope reads nothing
    sc = if match?({:ok, %{}}, sc), do: elem(sc, 1), else: sc

    with %{roots: roots} <- sc,
         {:ok, real} <- Polianka.Watches.Core.contained(path, roots, nil) do
      real
    else
      _ -> nil
    end
  end

  @doc false
  def tail_file(path, lines) do
    with {:ok, %{size: size}} <- File.stat(path),
         {:ok, f} <- File.open(path, [:read, :binary]) do
      try do
        n = min(size, @tail_max_bytes)
        {:ok, bin} = :file.pread(f, size - n, n)
        ls = bin |> String.replace_invalid() |> String.split(~r/\r?\n/)
        ls = if n < size, do: tl(ls), else: ls
        ls = if List.last(ls) == "", do: Enum.drop(ls, -1), else: ls
        Enum.take(ls, -lines)
      rescue
        _ -> []
      after
        File.close(f)
      end
    else
      _ -> []
    end
  end

  defp host_tail(nid, jid, lines, opts) do
    case host_rpc(nid, %{"type" => "job_tail", "id" => jid, "lines" => lines}, opts) do
      {:ok, r} ->
        ls = r["lines"] || (is_binary(r["text"]) && String.split(r["text"], "\n")) || []
        {:ok, %{lines: Enum.take(ls, -lines), source: "host"}}

      e ->
        e
    end
  end

  @doc "Stop a bg task (`bg:<id>`) or a swarm worker (`swarm:<sid>`) of session `nid`: rpc job_stop to its host."
  @spec job_stop(String.t(), String.t(), keyword) :: {:ok, map} | {:error, term}
  def job_stop(nid, jid, opts \\ []) do
    if String.starts_with?(jid, "bg:") or String.starts_with?(jid, "swarm:"),
      do: host_rpc(nid, %{"type" => "job_stop", "id" => jid}, opts),
      else: {:error, {:bad_arg, "only bg tasks and swarm workers can be stopped"}}
  end

  @doc "Wait (≤ t ms) for a session command's answer: `{:ok, data}` when done, `{:error, reason}` when it failed or got no answer."
  def await_cmd(nid, id, t) do
    with {:ok, tid} <- Read.topic_of(nid, min(t, 5_000)) do
      case safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        {:ok, %{"status" => s} = c} when s in ["ok", "applied"] -> {:ok, unwrap(c["data"] || c["result"])}
        {:ok, %{"status" => "failed"} = c} -> {:error, Enum.join(Enum.reject([c["error"], c["detail"]], &(&1 in [nil, ""])), ": ")}
        {:ok, %{"status" => s} = c} when s in ["queued", "sent", "pending", nil] -> {:error, c["error"] || "no answer from the session's host"}
        {:ok, %{} = c} -> {:error, c["error"] || c["status"]}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  defp host_rpc(nid, rpc, opts) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Read.topic_of(nid, t),
         {:ok, id} <- cmd(tid, nid, "rpc", %{"rpc" => rpc}, opts) do
      case safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        # a finished command keeps the host's answer in "data" and a failure's reason in "detail"
        {:ok, %{"status" => "ok"} = c} -> {:ok, unwrap(c["data"] || c["result"])}
        {:ok, %{"status" => "failed"} = c} -> {:error, Enum.join(Enum.reject([c["error"], c["detail"]], &(&1 in [nil, ""])), ": ")}
        {:ok, %{} = c} -> {:error, c["error"] || c["status"]}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  defp unwrap(%{"data" => %{} = d}), do: d
  defp unwrap(%{} = r), do: r
  defp unwrap(_), do: %{}

  # ------------------------------------------------------------------ audit #3 write ops (TS web/routes.py)
  # Root commands unless noted. Errors mirror the TS JSON errors: invalid_args → {:bad_arg, detail},
  # refused → {:refused, detail}, confirm_needed → {:confirm_needed, detail, widens},
  # grant_scope_too_broad → {:grant_scope_too_broad, detail}, tracked_code_not_grantable, 404 → :not_found.

  @doc "Pause a session (TS /api/nodes/{nid}/pause): `pause {node}` to the session."
  @spec pause(String.t(), keyword) :: cmd_result
  def pause(nid, opts \\ []), do: node_cmd(nid, "pause", %{"node" => nid}, opts)

  @doc "Drop the session's queued messages (TS /clear_queue): rpc clear_queue."
  @spec clear_queue(String.t(), keyword) :: cmd_result
  def clear_queue(nid, opts \\ []), do: node_cmd(nid, "rpc", %{"rpc" => %{"type" => "clear_queue"}}, opts)

  @doc "Send now (TS /send_now, routes.py:969): end the running step and run the queued messages. Not a Stop."
  @spec send_now(String.t(), keyword) :: cmd_result
  def send_now(nid, opts \\ []), do: node_cmd(nid, "rpc", %{"rpc" => %{"type" => "abort", "send_now" => true}}, opts)

  @doc "Compact the session's context (TS /compact): rpc compact."
  @spec compact(String.t(), keyword) :: cmd_result
  def compact(nid, opts \\ []), do: node_cmd(nid, "rpc", %{"rpc" => %{"type" => "compact"}}, opts)

  @doc "Handoff (TS /api/nodes/{sid}/handoff): `when` now | after_task | never."
  @spec handoff(String.t(), String.t(), keyword) :: cmd_result
  def handoff(nid, w, opts \\ []) do
    if w in ~w(now after_task never),
      do: node_cmd(nid, "handoff", %{"node" => nid, "when" => w}, opts),
      else: {:error, {:bad_arg, "when must be now|after_task|never"}}
  end

  @doc "Autonomy level of a session (TS /api/nodes/{nid}/autonomy): \"hold\" | \"ask\" | \"assume\" | nil (inherit)."
  @spec set_autonomy(String.t(), String.t() | nil, keyword) :: cmd_result
  def set_autonomy(nid, level, opts \\ []) do
    with {:ok, lv} <- level(level), do: node_cmd(nid, "set_autonomy", %{"node" => nid, "level" => lv}, opts)
  end

  @doc "Autonomy level of a whole topic (TS /api/topics/{tid}/autonomy): `set_autonomy {node: nil, level}`."
  @spec set_topic_autonomy(String.t(), String.t() | nil, keyword) :: cmd_result
  def set_topic_autonomy(tid, level, opts \\ []) do
    with {:ok, lv} <- level(level), do: topic_cmd(tid, "set_autonomy", %{"node" => nil, "level" => lv}, opts)
  end

  @doc "Hold: autonomy \"hold\" for a session (`s_…`) or a topic (`t_…`)."
  @spec hold(String.t(), keyword) :: cmd_result
  def hold("t_" <> _ = tid, opts), do: set_topic_autonomy(tid, "hold", opts)
  def hold(nid, opts), do: set_autonomy(nid, "hold", opts)
  def hold(id), do: hold(id, [])

  defp level(v) when v in [nil, "", "null", "None"], do: {:ok, nil}
  defp level(v) when v in ~w(hold ask assume), do: {:ok, v}
  defp level(_), do: {:error, {:bad_arg, "level must be hold|ask|assume"}}

  @doc "Pause (or `resume: true` resume) every session of a topic (TS /pause_all): `pause_all {resume}`."
  @spec pause_all(String.t(), keyword) :: cmd_result
  def pause_all(tid, opts \\ []), do: topic_cmd(tid, "pause_all", %{"resume" => opts[:resume] == true}, opts)

  @doc """
  ■ Stop all (TS /stop_all): rpc abort to every working/claimed session of the topic, manager first. Returns
  `{:ok, [command_id]}` (`[]` when nothing is working). `idem:` becomes `"<idem>:<nid>"` per session.
  """
  @spec stop_all(String.t(), keyword) :: {:ok, [String.t()]} | {:error, term}
  def stop_all(tid, opts \\ []) do
    with {:ok, rows} <- Read.table(tid, "sessions", opts) do
      rows
      |> Enum.filter(&(&1["topic"] in [tid, nil] and &1["status"] in ~w(working claimed)))
      |> Enum.sort_by(&{if(&1["is_root"] in [true, 1], do: 0, else: 1), &1["depth"] || 0, &1["id"]})
      |> Enum.reduce_while({:ok, []}, fn s, {:ok, acc} ->
        o = if opts[:idem], do: Keyword.put(opts, :idem, "#{opts[:idem]}:#{s["id"]}"), else: opts

        case cmd(tid, s["id"], "rpc", %{"rpc" => %{"type" => "abort"}}, o) do
          {:ok, id} -> {:cont, {:ok, acc ++ [id]}}
          e -> {:halt, e}
        end
      end)
    end
  end

  @doc "Archive a topic from the web (same op as the TUI's /api/topics/{tid}/archive): live sessions are paused first."
  @spec archive_topic(String.t(), keyword) :: {:ok, map} | {:error, term}
  def archive_topic(tid, _opts \\ []) do
    case PoliankaWeb.ExtHttp.Ops.archive_topic(tid, true, "human", "web") do
      {:ok, m} -> {:ok, m}
      {:error, _code, %{} = m} -> {:error, m["detail"] || m["error"] || "archive failed"}
    end
  end

  @doc "Relaunch now (TS /api/topics/{tid}/relaunch): `relaunch_root {}`, the root reloads when its turn ends."
  @spec relaunch_root(String.t(), keyword) :: cmd_result
  def relaunch_root(tid, opts \\ []), do: topic_cmd(tid, "relaunch_root", %{}, opts)

  @doc "Stale build: move every live session still on an old jcode build onto the current one once its run is idle. dry_run (default true) only lists the plan."
  @spec relaunch_stale(String.t(), keyword) :: cmd_result
  def relaunch_stale(tid, opts \\ []),
    do: topic_cmd(tid, "relaunch_stale", %{"dry_run" => Keyword.get(opts, :dry_run, true)}, opts)

  @doc "Close a topic on purpose: its live sessions stop when their turns end; reopening the manager resumes the children on the current jcode build."
  @spec close_topic(String.t(), keyword) :: cmd_result
  def close_topic(tid, opts \\ []), do: topic_cmd(tid, "close_topic", %{"topic" => tid}, opts)

  @topic_settings ~w(llm_ranking auto_approve_starts auto_relaunch)

  @doc "Topic switches (TS /llm_ranking, /auto_approve_starts, /auto_relaunch): `topic_settings {patch}`; the ext validates."
  @spec topic_settings(String.t(), map, keyword) :: cmd_result
  def topic_settings(tid, patch, opts \\ []) when is_map(patch) do
    patch = for {k, v} <- patch, k = to_string(k), k in @topic_settings, into: %{}, do: {k, truthy(v)}

    if patch == %{},
      do: {:error, {:bad_arg, "patch: " <> Enum.join(@topic_settings, "|")}},
      else: topic_cmd(tid, "topic_settings", %{"patch" => patch}, opts)
  end

  defp truthy(v) when is_boolean(v), do: v
  defp truthy(v), do: String.downcase(to_string(v)) in ~w(true 1 on yes)

  @doc """
  59: topic manager delegation (TS /api/topics/{tid}/delegation): `topic_settings {patch: {delegation: d}}`,
  d = %{"classes" => [...], "until" => iso} (built by TopicSettingsLive.delegation_patch/3) or nil to stop.
  The ext validates the record again and echoes topic.settings_changed.
  """
  @spec set_delegation(String.t(), map | nil, keyword) :: cmd_result
  def set_delegation(tid, d, opts \\ []) when is_map(d) or is_nil(d) do
    if is_map(d) and not (is_list(d["classes"]) and is_binary(d["until"])),
      do: {:error, {:bad_arg, "delegation: {classes, until} | nil"}},
      else: topic_cmd(tid, "topic_settings", %{"patch" => %{"delegation" => d}}, opts)
  end

  @doc """
  Option C: the topic's approved project roots (`topic_settings {patch: {project_roots: list}}`), the
  whole list of `%{"path", "by", "at"}` (built with `Polianka.ProjectRoots.add/3` / `remove/2`). Every
  path must pass `Polianka.ProjectRoots.validate/1`; the edge validates again.
  """
  @spec set_project_roots(String.t(), list, keyword) :: cmd_result
  def set_project_roots(tid, list, opts \\ []) when is_list(list) do
    bad = Enum.find(list, &(not (is_map(&1) and match?({:ok, _}, Polianka.ProjectRoots.validate(&1["path"])))))

    if bad,
      do: {:error, {:bad_arg, "project_roots: #{inspect(bad)}"}},
      else: topic_cmd(tid, "topic_settings", %{"patch" => %{"project_roots" => list}}, opts)
  end

  @modes ~w(research ops build studio)
  @stop ~w(the a an and or to of for in on at with from by is are be please can you could should it this that my our all into then check)

  @doc """
  Delegate a task (TS /api/topics/{tid}/delegate, routes.py:338). `how:` "manager" (default: `delegate` to the
  manager, queued while offline) | "direct" (`spawn` a fresh session, `context: fresh`). opts: `mode:` (default
  research), `name:`, `model:`, `thinking:`, `harness:` "jcode" (direct only; pi sessions are no longer started).
  """
  @spec delegate(String.t(), String.t(), keyword) :: cmd_result
  def delegate(tid, task, opts \\ []) do
    task = String.trim(task || "")
    how = to_string(opts[:how] || "manager")
    mode = to_string(opts[:mode] || "research")
    harness = to_string(opts[:harness] || "")
    name = blank(opts[:name])

    with {:ok, ts} <- Read.table(tid, "topics", opts),
         %{} = tr <- Enum.find(ts, &(&1["id"] == tid)) || {:error, :not_found} do
      err =
        cond do
          task == "" -> "Write the task first."
          how not in ~w(manager direct) -> "unknown action #{inspect(how)}"
          mode not in @modes -> "unknown mode #{inspect(mode)}"
          harness not in ["", "jcode"] or (harness != "" and how != "direct") -> "Sessions run on jcode."
          not is_binary(tr["root_session"]) -> "This topic's manager hasn't connected yet."
          name && not Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, name) -> "Name: lowercase letters, digits and dashes (max 40)."
          true -> nil
        end

      {dm, dt} = PoliankaWeb.SessionModels.default_for(tid, mode)
      extra = %{"model" => blank(opts[:model]) || dm, "thinking" => blank(opts[:thinking]) || dt}

      cond do
        err ->
          {:error, {:bad_arg, err}}

        how == "manager" ->
          args = Map.merge(%{"task" => task, "mode" => mode, "name" => name}, extra) |> drop_nil()
          cmd(tid, tr["root_session"], "delegate", args, opts)

        true ->
          args =
            %{"name" => name || slug_name(tid, task, opts), "task" => task, "mode" => mode, "context" => "fresh",
              "harness" => blank(harness)}
            |> Map.merge(extra)
            |> drop_nil()

          cmd(tid, tr["root_session"], "spawn", args, opts)
      end
    end
  end

  @doc "Start a session directly (TS delegate how=direct → `spawn`)."
  @spec spawn(String.t(), String.t(), keyword) :: cmd_result
  def spawn(tid, task, opts \\ []), do: delegate(tid, task, Keyword.put(opts, :how, "direct"))

  defp slug_name(tid, task, opts) do
    words = Regex.scan(~r/[a-z0-9]+/, String.downcase(task)) |> List.flatten() |> Enum.reject(&(&1 in @stop)) |> Enum.take(3)
    base = (if(words == [], do: ["task"], else: words) |> Enum.join("-") |> String.slice(0, 32) |> String.trim("-")) |> then(&if(&1 == "", do: "task", else: &1))
    taken = case Read.table(tid, "sessions", opts) do {:ok, rs} -> MapSet.new(rs, & &1["name"]); _ -> MapSet.new() end
    Stream.iterate(2, &(&1 + 1)) |> Enum.reduce_while(base, fn i, n ->
      if MapSet.member?(taken, n), do: {:cont, "#{String.slice(base, 0, 30)}-#{i}"}, else: {:halt, n}
    end)
  end

  @doc "Review a result (TS /api/results/{rid}/review): status accepted | rejected | unreview. opts `note:`, `superseded_by:`, `topic:`."
  @spec review_result(String.t(), String.t(), keyword) :: cmd_result
  def review_result(rid, status, opts \\ []) do
    if status in ~w(accepted rejected unreview) do
      args = for k <- [:note, :superseded_by], v = blank(opts[k]), into: %{"result" => rid, "status" => status}, do: {to_string(k), v}
      with {:ok, tid} <- result_topic(rid, opts), do: root_cmd(tid, "review_result", args, opts)
    else
      {:error, {:bad_arg, "status must be accepted|rejected|unreview"}}
    end
  end

  @spec accept_result(String.t(), keyword) :: cmd_result
  def accept_result(rid, opts \\ []), do: review_result(rid, "accepted", opts)

  @doc "Ask for an independent review (TS /request-review): `request_review {result, model?, focus?}`."
  @spec request_review(String.t(), keyword) :: cmd_result
  def request_review(rid, opts \\ []) do
    args = for k <- [:model, :focus], v = blank(opts[k]), into: %{"result" => rid}, do: {to_string(k), v}
    with {:ok, tid} <- result_topic(rid, opts), do: root_cmd(tid, "request_review", args, opts)
  end

  defp result_topic(rid, opts) do
    with {:ok, tid} <- need_topic(opts), {:ok, _} <- find_row(tid, "results", rid, opts), do: {:ok, tid}
  end

  @doc "Withdraw an open ask (TS /api/asks/{aid}/withdraw): `answer_ask {ask, withdraw: true}` to the asking session."
  @spec withdraw_ask(String.t(), keyword) :: cmd_result
  def withdraw_ask(aid, opts \\ []) do
    with {:ok, ask} <- Read.ask(aid, opts),
         do: cmd(ask["topic"] || opts[:topic], ask["node"], "answer_ask", %{"ask" => aid, "withdraw" => true}, opts)
  end

  @doc "Keep an assumption (TS /api/assumptions/{lid}/keep): ledger append status confirm. Needs `topic:`."
  @spec keep_assumption(String.t(), keyword) :: cmd_result
  def keep_assumption(lid, opts \\ []) do
    with {:ok, t} <- ledger_target(lid, opts),
         do: ledger_cmd(t["topic"], "append", Map.merge(%{"kind" => "status", "target" => lid, "op" => "confirm"}, by_human()), opts)
  end

  @doc "Override an assumption (TS /override): an agreement superseding it, from `option:` (its id) or `text:`. Needs `topic:`."
  @spec override_assumption(String.t(), keyword) :: cmd_result
  def override_assumption(lid, opts \\ []) do
    with {:ok, t} <- ledger_target(lid, opts) do
      f = fields(t)
      os = Map.new(List.wrap(f["options"]), &{to_string(&1["id"]), &1})
      opt = opts[:option]
      text = String.trim(opts[:text] || "")

      text =
        if text == "" and opt != nil and Map.has_key?(os, to_string(opt)),
          do: "#{f["question"] || t["text"]} → #{os[to_string(opt)]["label"]}",
          else: text

      if text == "" do
        {:error, {:bad_arg, "option or text required"}}
      else
        text = String.slice(text, 0, 300)

        e = %{"kind" => "entry", "type" => "agreement", "topic" => t["topic"], "text" => text, "supersedes" => lid,
              "status" => "active", "links" => [%{"kind" => "ledger", "ref" => lid}],
              "fields" => %{"decision" => text, "decided_by" => "human", "option" => opt}} |> Map.merge(by_human())

        ledger_cmd(t["topic"], "supersede", e, opts)
      end
    end
  end

  @doc "Supersede a ledger entry with new text (TS /api/ledger/{eid}/supersede). opts `body:`, `reason:`, `topic:`."
  @spec supersede_ledger(String.t(), String.t(), keyword) :: cmd_result
  def supersede_ledger(eid, text, opts \\ []) do
    text = (text || "") |> String.split() |> Enum.join(" ")

    with {:ok, t} <- ledger_target(eid, opts) do
      if text == "" or String.length(text) > 300 do
        {:error, {:bad_arg, "text must be 1–300 chars"}}
      else
        f = fields(t)
        f = if t["type"] == "policy" and Map.has_key?(f, "verbatim"), do: Map.put(f, "verbatim", text), else: f

        e = %{"kind" => "entry", "type" => t["type"], "topic" => t["topic"], "text" => text,
              "body" => if(opts[:body] != nil, do: opts[:body], else: t["body"]), "tags" => dec(t["tags"]) || [],
              "links" => dec(t["links"]) || [], "thread" => t["thread"], "scope" => dec(t["scope"]), "fields" => f,
              "supersedes" => eid, "supersede_reason" => blank(opts[:reason]), "status" => "active"} |> Map.merge(by_human())

        ledger_cmd(t["topic"], "supersede", e, opts)
      end
    end
  end

  @doc "Ledger status op (TS /api/ledger/{eid}/status): revert | pin | unpin | confirm | reject. opts `note:`, `topic:`."
  @spec ledger_status(String.t(), String.t(), keyword) :: cmd_result
  def ledger_status(eid, op, opts \\ []) do
    if op in ~w(revert pin unpin confirm reject) do
      with {:ok, t} <- ledger_target(eid, opts) do
        rec = %{"kind" => "status", "target" => eid, "op" => op, "note" => blank(opts[:note])}
        ledger_cmd(t["topic"], if(op == "revert", do: "revert", else: "append"), rec, opts)
      end
    else
      {:error, {:bad_arg, "op must be revert|pin|unpin|confirm|reject"}}
    end
  end

  @doc "Revoke a policy (TS /api/policies/{pid}/revoke): a grant's policy → `grant {op: revoke}`, else ledger revert. Needs `topic:`."
  @spec revoke_policy(String.t(), keyword) :: cmd_result
  def revoke_policy(pid, opts \\ []) do
    with {:ok, t} <- ledger_target(pid, opts) do
      if fields(t)["role"] == "grant" or t["role"] == "grant",
        do: root_cmd(t["topic"], "grant", %{"op" => "revoke", "policy" => pid}, opts),
        else: ledger_cmd(t["topic"], "revert", %{"kind" => "status", "target" => pid, "op" => "revert", "note" => blank(opts[:note])}, opts)
    end
  end

  @doc "Reset a guard group (TS /api/topics/{tid}/guards/{group}/reset): `watch_ctl {guard, op: reset_guard}` to the root."
  @spec reset_guard(String.t(), String.t(), keyword) :: cmd_result
  def reset_guard(tid, group, opts \\ []), do: root_cmd(tid, "watch_ctl", %{"guard" => group, "op" => "reset_guard"}, opts)

  @doc "Resolve an intent (TS /api/intents/{iid}/resolve): verdict happened | did_not_happen | unknown; to its owner, else the root. Needs `topic:`."
  @spec resolve_intent(String.t(), String.t(), keyword) :: cmd_result
  def resolve_intent(iid, verdict, opts \\ []) do
    with {:ok, tid} <- need_topic(opts), {:ok, i} <- find_row(tid, "intents", iid, opts) do
      if verdict in ~w(happened did_not_happen unknown) do
        with {:ok, node} <- owner_or_root(tid, i["node"], opts),
             do: cmd(tid, node, "intent_resolve", %{"intent" => iid, "verdict" => verdict, "note" => opts[:note] || ""}, opts)
      else
        {:error, {:bad_arg, "verdict must be happened|did_not_happen|unknown"}}
      end
    end
  end

  @ledger_types ~w(fact agreement decision policy)

  @doc "Add a ledger entry as Lili (TS POST /api/topics/{tid}/ledger): `text` 1-300 chars, opts `type:` (fact), `body:`."
  @spec add_ledger(String.t(), String.t(), keyword) :: cmd_result
  def add_ledger(tid, text, opts \\ []) do
    text = (text || "") |> String.split() |> Enum.join(" ")
    type = blank(opts[:type]) || "fact"

    cond do
      text == "" or String.length(text) > 300 -> {:error, {:bad_arg, "text must be 1–300 chars (move detail to body)"}}
      type not in @ledger_types -> {:error, {:bad_arg, "type must be " <> Enum.join(@ledger_types, "|")}}
      true ->
        f = if type == "policy", do: %{"effect" => "prefer", "match" => %{}}, else: %{}

        e = %{"kind" => "entry", "type" => type, "topic" => tid, "text" => text, "body" => blank(opts[:body]), "tags" => [],
              "status" => "active", "fields" => f} |> Map.merge(by_human())

        ledger_cmd(tid, "append", e, opts)
    end
  end

  @doc "Remove a watch (TS watches page Remove): `watch_ctl {watch, op: remove}` to its owner, else the root. Needs `topic:`."
  @spec remove_watch(String.t(), keyword) :: cmd_result
  def remove_watch(wid, opts \\ []),
    do: watch_ctl(wid, %{"op" => "remove", "reason" => blank(opts[:reason]) || "removed by Lili"}, opts)

  @doc "Edit a watch's schedule (TS watches page Edit): `watch_ctl {watch, op: edit, patch}`; patch keys every | timeout | max_runtime."
  @spec edit_watch(String.t(), map, keyword) :: cmd_result
  def edit_watch(wid, patch, opts \\ []) when is_map(patch) do
    p = for {k, v} <- patch, k in ~w(every timeout max_runtime), v = blank(v), into: %{}, do: {k, v}
    if p == %{}, do: {:error, {:bad_arg, "nothing to change"}}, else: watch_ctl(wid, %{"op" => "edit", "patch" => p}, opts)
  end

  defp watch_ctl(wid, args, opts) do
    with {:ok, tid} <- need_topic(opts), {:ok, ws} <- Read.table(tid, "watches", opts), {:ok, root} <- root_of(tid, opts) do
      owner = Enum.find_value(ws, &(&1["id"] == wid && &1["owner"])) || root
      cmd(tid, owner, "watch_ctl", Map.put(args, "watch", wid), opts)
    end
  end

  @continue_text "Resume your task. Your last turn stopped on ~s."

  @doc "Continue after a turn error (TS /api/inbox/{iid}/continue): a follow_up to the item's session. Needs `topic:`."
  @spec continue_inbox(String.t(), keyword) :: cmd_result
  def continue_inbox(iid, opts \\ []) do
    with {:ok, tid} <- need_topic(opts), {:ok, it} <- find_row(tid, "inbox_items", iid, opts) do
      cond do
        it["source_type"] != "turn_error" or not is_binary(it["node"]) -> {:error, {:bad_arg, "not a stopped turn"}}
        it["state"] != "open" -> {:error, {:refused, "the session already carried on; nothing was sent"}}
        true ->
          label = blank(it["takeaway"]) || "an error"
          text = :io_lib.format(@continue_text, [label]) |> IO.iodata_to_binary()
          cmd(tid, it["node"], "rpc", %{"rpc" => %{"type" => "follow_up", "message" => text}},
            Keyword.put(opts, :idem, "continue:#{iid}:#{it["node"]}"))
      end
    end
  end

  @doc "Dismiss an inbox item for Lili (TS /api/inbox/{iid}/dismiss). Open asks can only be snoozed. Needs `topic:`."
  @spec dismiss_inbox(String.t(), keyword) :: {:ok, String.t()} | {:error, term}
  def dismiss_inbox(iid, opts \\ []) do
    with {:ok, tid} <- need_topic(opts), {:ok, it} <- find_row(tid, "inbox_items", iid, opts) do
      if it["source_type"] == "ask" and it["state"] == "open",
        do: {:error, {:refused, "open asks can be snoozed but not dismissed"}},
        else: (PoliankaWeb.InboxLive.Human.dismiss(iid); {:ok, iid})
    end
  end

  @doc "Snooze an inbox item (TS /api/inbox/{iid}/snooze): opts `hours:` (1). Needs `topic:`."
  @spec snooze_inbox(String.t(), keyword) :: {:ok, String.t()} | {:error, term}
  def snooze_inbox(iid, opts \\ []) do
    h = opts[:hours] || 1

    with {:ok, tid} <- need_topic(opts), {:ok, _} <- find_row(tid, "inbox_items", iid, opts) do
      if is_number(h) and h > 0,
        do: (PoliankaWeb.InboxLive.Human.snooze(iid, System.os_time(:second) + round(h * 3600)); {:ok, iid}),
        else: {:error, {:bad_arg, "hours must be a positive number"}}
    end
  end

  @doc """
  Change a session's access (TS /api/nodes/{nid}/access, D51): `set_access {node, access, confirm_widen}`. The manager's
  access is fixed (`{:refused, _}`); a widening without `confirm_widen: true` is `{:confirm_needed, msg, widens}`.
  """
  @spec set_access(String.t(), map | String.t(), keyword) :: cmd_result | {:error, {:confirm_needed, String.t(), [String.t()]}}
  def set_access(nid, access, opts \\ []) do
    with {:ok, s} <- Read.node(nid, opts) do
      acc = Access.arg(access)
      confirm = opts[:confirm_widen] == true
      wide = if acc, do: Access.widens(dec(s["access"]), acc), else: []

      cond do
        s["is_root"] in [true, 1] -> {:error, {:refused, "the manager's access is fixed (read-only)"}}
        acc == nil -> {:error, {:bad_arg, "access must be an Access object"}}
        wide != [] and not confirm -> {:error, {:confirm_needed, "widens access (#{Enum.join(wide, "; ")}): confirm first", wide}}
        true -> cmd(s["topic"], nid, "set_access", %{"node" => nid, "access" => acc, "confirm_widen" => confirm}, opts)
      end
    end
  end

  @doc """
  One-tap grant from a suggestion (TS /api/grants/allow): `class` (action → topic_action), a narrow `scope`
  (hosts / remotes / paths / actions; never `any` or a regex), `when` "24h" | "topic". `grant {op: create}` to the root.
  """
  @spec allow_grant(String.t(), String.t(), map | String.t(), String.t(), keyword) :: cmd_result
  def allow_grant(tid, cls, scope, w, opts \\ []) do
    cls = if cls == "action", do: "topic_action", else: cls
    raw = if is_binary(scope), do: (case JSON.decode(scope) do {:ok, m} -> m; _ -> nil end), else: scope

    cond do
      cls == "tracked_code" -> {:error, :tracked_code_not_grantable}
      cls not in Grants.classes() -> {:error, {:bad_arg, "class must be " <> Enum.join(Grants.classes(), "|")}}
      w not in ~w(24h topic) -> {:error, {:bad_arg, "when must be 24h|topic"}}
      not is_map(raw) or raw["any"] not in [nil, false] or raw["cmd_regex"] not in [nil, ""] ->
        {:error, {:grant_scope_too_broad, "only a narrow scope (hosts, remotes, paths, actions) can be allowed in one tap"}}
      true ->
        sc = for k <- Grants.narrow_keys(), raw[k] not in [nil, "", []], into: %{}, do: {k, Grants.split(raw[k])}

        case Grants.scope_problem(sc) do
          nil ->
            allows = Grants.describe(cls, sc)
            args = %{"op" => "create", "d12_class" => cls, "scope" => sc, "via" => "suggestion", "allows" => allows, "when" => w,
                     "note" => "#{allows} (allowed from a suggestion, until revoked)"}
            root_cmd(tid, "grant", args, opts)

          p ->
            {:error, {:grant_scope_too_broad, p}}
        end
    end
  end

  @doc """
  "Manager runs actions without a tap": one human `topic_action` grant covering EVERY action of the topic (`scope.actions ["*"]`),
  `w` = "24h" | "7d" | "topic" (until revoked). Only a human UI call reaches here (the root refuses a non-human `grant` actor); the
  runs it covers are still health-checked, roll back and are audited with Undo. Revoke = `revoke_policy/2`.
  """
  @spec allow_all_actions(String.t(), String.t(), keyword) :: cmd_result
  def allow_all_actions(tid, w, opts \\ []) do
    # grants never expire: the old 24h / 7d answers are accepted and mean "until revoked"
    if w in ["24h", "7d", "topic"] do
      args = %{"op" => "create", "d12_class" => "topic_action", "scope" => %{"actions" => ["*"]}, "via" => "settings", "when" => "topic",
               "allows" => "run any action without asking", "note" => "manager runs actions without a tap (until revoked)"}

      root_cmd(tid, "grant", args, opts)
    else
      {:error, {:bad_arg, "when must be 24h|7d|topic"}}
    end
  end

  @doc """
  Create a grant from the form (TS /api/topics/{tid}/grants). With `"d12_class"` (data_delete | publish | upload):
  `grant {op: create}` to the root (scope from `scope` / `paths` / `hosts` / `remotes` / `cmd_regex`, optional
  `expires_at`, `max_uses`, `note`). Without: a non-D12 allow policy appended to the ledger.
  """
  @spec create_grant(String.t(), map, keyword) :: cmd_result
  def create_grant(tid, b, opts \\ []) when is_map(b) do
    case b["d12_class"] do
      "tracked_code" ->
        {:error, :tracked_code_not_grantable}

      cls when cls in ~w(data_delete publish upload) ->
        sc = if is_map(b["scope"]), do: Map.take(b["scope"], ~w(paths hosts remotes actions cmd_regex any)), else: %{}
        sc = Enum.reduce(~w(paths hosts remotes), sc, fn k, a -> if b[k] not in [nil, "", []], do: Map.put(a, k, Grants.split(b[k])), else: a end)
        sc = if b["cmd_regex"] not in [nil, ""], do: Map.put(sc, "cmd_regex", b["cmd_regex"]), else: sc

        case Grants.scope_problem(sc) do
          nil ->
            args = %{"op" => "create", "d12_class" => cls, "scope" => sc, "note" => b["note"] || "", "via" => "form"}
            args = if b["expires_at"] not in [nil, ""], do: Map.put(args, "expires_at", b["expires_at"]), else: args
            case if(b["max_uses"] in [nil, ""], do: :none, else: to_int(b["max_uses"])) do
              :none -> root_cmd(tid, "grant", args, opts)
              n when is_integer(n) and n > 0 -> root_cmd(tid, "grant", Map.put(args, "max_uses", n), opts)
              _ -> {:error, {:bad_arg, "max_uses must be a positive whole number"}}
            end

          p ->
            {:error, {:grant_scope_too_broad, p}}
        end

      nil ->
        text = (b["text"] || b["note"] || "allowed") |> to_string() |> String.split() |> Enum.join(" ")
        m = for k <- ~w(class cmd_regex path_glob), b[k] not in [nil, ""], into: %{}, do: {k, b[k]}
        f = %{"effect" => "allow", "match" => m, "enforce" => if(m == %{}, do: "prompt", else: "code"), "verbatim" => text}
        e = %{"kind" => "entry", "type" => "policy", "topic" => tid, "text" => text, "body" => nil, "tags" => [], "status" => "active", "fields" => f} |> Map.merge(by_human())
        ledger_cmd(tid, "append", e, opts)

      _ ->
        {:error, {:bad_arg, "d12_class must be data_delete|publish|upload"}}
    end
  end

  @doc "Resend a command (TS /api/commands/{cid}/resend): same node, op and args, no idem key. Needs `topic:`."
  @spec resend_command(String.t(), keyword) :: cmd_result
  def resend_command(cid, opts \\ []) do
    with {:ok, tid} <- need_topic(opts),
         {:ok, %{} = c} <- safe(fn -> Topic.get_command(tid, cid, Read.timeout(opts)) end) |> found() do
      # R4: a resend keeps the stored command's actor (an agent command is never laundered into a human one)
      cmd(tid, c["node"], c["op"], c["args"] || %{}, opts |> Keyword.delete(:idem) |> Keyword.put(:actor, replay_actor(c["actor"])))
    end
  end

  @doc false
  def replay_actor(a) when is_binary(a) and a != "", do: a
  def replay_actor(_), do: "agent"

  defp found({:ok, %{} = c}), do: {:ok, c}
  defp found({:ok, _}), do: {:error, :not_found}
  defp found({:error, _} = e), do: e
  defp found(nil), do: {:error, :not_found}
  defp found(other), do: {:error, other}

  @doc """
  Rename a topic (hub-side like TS rename.py: a `topic.renamed` event, never sent to the root). Names are slugs
  (`[a-z0-9-]`, max 40); `{:error, :empty_name}` / `{:error, {:name_taken, tid}}`. Returns `{:ok, %{"name", "title", "from"}}`.
  """
  @spec rename_topic(String.t(), String.t(), keyword) :: {:ok, map} | {:error, term}
  def rename_topic(tid, new_name, opts \\ []) do
    raw = String.trim(new_name || "")
    name = raw |> String.downcase() |> String.replace(~r/[^a-z0-9-]+/, "-") |> String.replace(~r/-+/, "-") |> String.trim("-") |> String.slice(0, 40)
    t = Read.timeout(opts)

    with {:ok, ts} <- Read.table(tid, "topics", opts),
         %{} = row <- Enum.find(ts, &(&1["id"] == tid)) || {:error, :not_found} do
      old = row["name"]
      old_title = row["title"] || ""

      taken =
        case Read.topics(opts) do
          {:ok, l} -> Enum.find_value(l, &(Map.get(&1, :name) == name and Map.get(&1, :id) != tid and Map.get(&1, :id)))
          _ -> nil
        end

      cond do
        name == "" -> {:error, :empty_name}
        name == old -> {:ok, %{"topic" => tid, "name" => old, "title" => old_title, "from" => old, "unchanged" => true}}
        taken -> {:error, {:name_taken, taken}}
        true ->
          title = if old_title in ["", old], do: name, else: old_title

          ev = %{"type" => "topic.renamed", "node" => row["root_session"], "takeaway" => "renamed from #{old} to #{name}",
                 "payload" => %{"topic" => tid, "from" => old, "to" => name, "title_from" => old_title, "title_to" => title,
                                "actor" => "human", "via" => "web"}}

          case safe(fn -> Topic.append(tid, [ev], t) end) do
            {:ok, _} -> {:ok, %{"topic" => tid, "name" => name, "title" => title, "from" => old, "slug_changed" => raw != name}}
            {:error, e} -> {:error, e}
            other -> {:error, other}
          end
      end
    end
  end

  # -------- helpers for the ops above

  defp topic_cmd(tid, op, args, opts) when is_binary(tid), do: cmd(tid, nil, op, args, opts)
  defp topic_cmd(_, _, _, _), do: {:error, {:bad_arg, "topic: required"}}

  defp ledger_cmd(tid, op, entry, opts) when is_binary(tid), do: root_cmd(tid, "ledger", %{"op" => op, "entry" => entry}, opts)
  defp ledger_cmd(_, _, _, _), do: {:error, {:bad_arg, "topic required"}}

  defp ledger_target(eid, opts) do
    with {:ok, tid} <- need_topic(opts), {:ok, r} <- find_row(tid, "ledger_entries", eid, opts),
         do: {:ok, Map.update(r, "topic", tid, &(&1 || tid))}
  end

  defp need_topic(opts), do: if(is_binary(opts[:topic]), do: {:ok, opts[:topic]}, else: {:error, {:bad_arg, "topic: required"}})

  defp find_row(tid, table, id, opts) do
    with {:ok, rows} <- Read.table(tid, table, opts),
         do: (case Enum.find(rows, &(&1["id"] == id)) do nil -> {:error, :not_found}; r -> {:ok, r} end)
  end

  defp owner_or_root(tid, owner, opts) do
    case is_binary(owner) && find_row(tid, "sessions", owner, opts) do
      {:ok, _} -> {:ok, owner}
      _ -> root_of(tid, opts)
    end
  end

  defp fields(t), do: dec(t["fields"]) || %{}
  defp dec(v) when is_binary(v), do: (case JSON.decode(v) do {:ok, x} -> x; _ -> nil end)
  defp dec(v), do: v
  defp by_human, do: %{"by" => %{"kind" => "human", "node" => nil, "via" => "web"}, "source" => %{"by" => "human"}}
  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v) when is_binary(v), do: (case String.trim(v) do "" -> nil; s -> s end)
  defp blank(v), do: v
  defp drop_nil(m), do: Map.reject(m, fn {_, v} -> v == nil end)
  defp to_int(v) when is_integer(v), do: v
  # malformed numbers are a bad argument (400), never a crash (H42)
  defp to_int(v), do: (case Integer.parse(String.trim(to_string(v))) do {n, ""} -> n; _ -> nil end)

  # ------------------------------------------------------------------ plumbing

  defp node_cmd(nid, op, args, opts) do
    with {:ok, tid} <- Read.topic_of(nid, Read.timeout(opts)), do: cmd(tid, nid, op, args, opts)
  end

  defp root_cmd(tid, op, args, opts) when is_binary(tid) do
    with {:ok, root} <- root_of(tid, opts), do: cmd(tid, root, op, args, opts)
  end

  defp root_cmd(_, _, _, _), do: {:error, {:bad_arg, "topic: required"}}

  defp root_of(tid, opts) do
    with {:ok, ts} <- Read.table(tid, "topics", opts) do
      case Enum.find(ts, &(&1["id"] == tid)) do
        %{"root_session" => r} when is_binary(r) -> {:ok, r}
        _ -> {:error, :not_found}
      end
    end
  end

  defp cmd(tid, node, op, args, opts) do
    t = Read.timeout(opts)

    with {:ok, _} <- Read.ensure_topic(tid, t) do
      c = %{"op" => op, "args" => args, "node" => node, "actor" => opts[:actor] || "human", "via" => "web", "idem_key" => opts[:idem]}

      case safe(fn -> Topic.command(tid, c, t) end) do
        {:ok, %{"id" => id}} -> {:ok, id}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  defp safe(f) do
    f.()
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:exit, r}}
  end

  # ------------------------------------------------------------------ hub pages lane (settings, pair, presence)

  @doc "Approve or deny a pairing code from the /pair page (TS pairing.decide via web)."
  def decide_pair(code, approve?) do
    {:ok, PoliankaWeb.ExtHttp.HostStore.decide(code, approve? == true, "web")}
  rescue
    e in PoliankaWeb.ExtHttp.HostStore.PairError -> {:error, e.detail}
  end

  @doc "Mint a token for a workstation alias (TS settings add host): `{:ok, token}` shown once."
  def add_workstation(alias) do
    a = String.trim(alias || "")
    if Regex.match?(~r/\A[A-Za-z0-9._-]{1,40}\z/, a),
      do: {:ok, PoliankaWeb.ExtHttp.HostStore.add_host(a)},
      else: {:error, "Name: letters, digits, dot, dash or underscore (max 40)."}
  end

  @doc "Revoke every token of a workstation alias."
  def revoke_workstation(alias), do: (PoliankaWeb.ExtHttp.HostStore.revoke_host(alias); {:ok, alias})

  @doc "Presence I am here / away / auto (TS /api/topics/{tid}/presence): `presence {state, until?}` topic op."
  def set_presence(tid, state, opts \\ []) do
    if state in ~w(present away auto),
      do: topic_cmd(tid, "presence", drop_nil(%{"state" => state, "until" => blank(opts[:until])}), opts),
      else: {:error, {:bad_arg, "state: present|away|auto"}}
  end

  @doc "Unarchive a topic from the web (archive page)."
  def unarchive_topic(tid, _opts \\ []) do
    case PoliankaWeb.ExtHttp.Ops.unarchive_topic(tid, "human", "web") do
      {:ok, m} -> {:ok, m}
      {:error, _code, %{} = m} -> {:error, m["detail"] || m["error"] || "unarchive failed"}
    end
  end
end
