defmodule PoliankaWeb.Actions.Sessions do
  @moduledoc """
  Session-level actions: send, abort, answer an ask, model, complete, resume, archive and delete.
  """
  alias Polianka.Topic
  alias PoliankaWeb.Actions.{Cmd, Recovery}
  alias PoliankaWeb.Actions.Access
  alias PoliankaWeb.Read

  @archivable ~w(complete stopped)

  @doc "Send text. `mode:` :send (prompt, steers when streaming) | :steer | :follow_up. A completed session is reopened with the text."
  @spec send(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def send(nid, text, opts \\ []) when is_binary(text) do
    with {:ok, s} <- Read.node(nid, opts) do
      cond do
        String.trim(text) == "" ->
          {:error, {:bad_arg, "empty message"}}

        # Lili 11-24: talking to a ✔ session reopens it (session.reopened) and runs the message
        s["status"] == "complete" ->
          Cmd.cmd(s["topic"], nid, "reopen_session", %{"node" => nid, "text" => text}, opts)

        true ->
          type =
            case Keyword.get(opts, :mode, :send) do
              :send -> "prompt"
              :steer -> "steer"
              :follow_up -> "follow_up"
            end

          rpc = %{"type" => type, "message" => text}
          rpc = if type == "prompt", do: Map.put(rpc, "streamingBehavior", "steer"), else: rpc
          Cmd.cmd(s["topic"], nid, "rpc", %{"rpc" => rpc}, opts)
      end
    end
  end

  @spec abort(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def abort(nid, opts \\ []), do: Cmd.node_cmd(nid, "rpc", %{"rpc" => %{"type" => "abort"}}, opts)

  @doc "Answer an ask. `answer`: option string, `%{\"text\" => ..}`, `%{\"option\" => ..}` or `%{\"answers\" => ..}`. Needs `topic:` or `node:` opt."
  @spec answer_ask(String.t(), term, keyword) :: PoliankaWeb.Actions.cmd_result()
  def answer_ask(aid, answer, opts \\ []) do
    with {:ok, ask} <- Read.ask(aid, opts) do
      args = answer_args(ask, answer)
      args = wrap_question_set(ask, args)
      access? = to_string(ask["irreversible_class"]) == "access"
      args = if args["option"] != "edit" or not access?, do: Map.delete(args, "access"), else: args
      args = if args["access"], do: Map.put(args, "access", Access.arg(args["access"])), else: args
      args = handler_record(ask, args)

      case answer_problem(ask, args, access?) do
        nil ->
          # the broker's verdict wins: if it refused (expired, unknown, no edge), the card stays open
          case broker_answer(ask, aid, args, opts) do
            {:error, e} -> {:error, {:broker, e}}
            _ -> Cmd.cmd(ask["topic"] || opts[:topic], ask["node"], "answer_ask", Map.put(args, "ask", aid), opts)
          end

        problem ->
          problem
      end
    end
  end

  # an access or action answer carries the card's record, read here from the ask (never from the client's args), so the
  # edge knows the class and runs the grant or action itself instead of sending the answer to the session as text
  defp handler_record(ask, args) do
    if to_string(ask["irreversible_class"]) in ~w(access action),
      do: Map.put(args, "ask_record", Polianka.Topic.NativeAnswer.ask_record(ask)),
      else: args
  end

  defp answer_args(_ask, %{} = m) do
    m
    |> Map.take(["option", "text", "answers", "access", "model", "thinking", "sha"])
    |> Map.reject(fn {_, v} -> v in [nil, ""] end)
  end

  defp answer_args(ask, s) when is_binary(s) do
    # TS: a typed answer that names no option is free text only when the card allows it
    case option_id(opts_of(ask), s) do
      nil ->
        if opts_of(ask) != [] and ask["allow_free_text"] in [false, 0],
          do: %{"option" => s},
          else: %{"text" => s}

      id ->
        %{"option" => id}
    end
  end

  # the first reason the answer cannot be sent, as the error tuple to return; nil when it can go
  defp answer_problem(ask, args, access?) do
    cond do
      ask["status"] != "open" ->
        {:error, :not_open}

      Map.drop(args, ["sha"]) == %{} ->
        {:error, {:bad_arg, "option or text required"}}

      Map.has_key?(args, "access") and args["access"] == nil ->
        {:error, {:bad_arg, "access must be an Access object"}}

      access? and args["option"] == "edit" and args["access"] == nil ->
        {:error, {:bad_arg, "option edit needs the edited access"}}

      true ->
        case Polianka.Asks.AnswerCheck.check(ask, Map.drop(args, ["access", "model", "thinking", "sha"])) do
          {:error, e} -> {:error, {:bad_arg, e}}
          _ -> nil
        end
    end
  end

  # a broker card (hub_run_approved): once | topic24 approve the run, deny drops it; the
  # broker's ask id is the idempotency key, so a repeated answer never runs it twice. The broker
  # lives on the session's edge: called directly when it runs in this node, else sent to that
  # edge as an EdgeLink command (`broker_answer`, idem_key `broker:<ask>`).
  defp broker_answer(ask, aid, args, opts) do
    ask = Map.put_new(ask, "id", aid)

    if Polianka.Broker.Glue.broker_ask?(ask) and args["option"] do
      server = opts[:broker] || Polianka.Broker
      approver = opts[:approver] || "lili"

      if Polianka.Locality.local?(server, cross: true) do
        Polianka.Broker.Glue.answer(server, aid, approver, args["option"])
      else
        PoliankaWeb.Actions.BrokerRemote.answer(ask, aid, args, approver, opts)
      end
    end
  end

  # Options are plain strings or %{"id", "label"} maps (access, action and start cards):
  # a button may send either the id or the label; the root expects the id.
  # A question-set ask (`questions`) takes `answers: %{qid => ..}`. The card's single answer box and its
  # option buttons send a bare option/text, which AnswerCheck refuses ("answers: {q1: ..} required for a
  # question set"). A one-question set is that answer for its only question; a bigger set needs `answers`.
  defp wrap_question_set(ask, args) do
    qs =
      ask["questions"]
      |> then(
        &if(is_binary(&1),
          do:
            case JSON.decode(&1) do
              {:ok, l} -> l
              _ -> []
            end,
          else: &1
        )
      )
      |> List.wrap()

    case qs do
      [%{} = q] when not is_map_key(args, "answers") and (is_map_key(args, "option") or is_map_key(args, "text")) ->
        qopts =
          case q["options"] do
            l when is_list(l) -> l
            _ -> []
          end

        {opt, text} = {args["option"], args["text"]}
        opt = if opt, do: option_id(qopts, to_string(opt)) || opt

        a =
          if q["multi"] in [true, 1],
            do: %{"options" => List.wrap(opt), "text" => text},
            else: %{"option" => opt, "text" => text}

        a = Map.reject(a, fn {_, v} -> v in [nil, []] end)
        args |> Map.drop(["option", "text"]) |> Map.put("answers", %{to_string(q["id"]) => a})

      _ ->
        args
    end
  end

  defp opts_of(ask) do
    case ask["options"] do
      b when is_binary(b) ->
        case JSON.decode(b) do
          {:ok, l} when is_list(l) -> l
          _ -> []
        end

      l when is_list(l) ->
        l

      _ ->
        []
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
  @spec set_model(String.t(), String.t() | nil, String.t() | nil, keyword) :: PoliankaWeb.Actions.cmd_result()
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

    if rpc, do: Cmd.node_cmd(nid, "rpc", %{"rpc" => rpc}, opts), else: {:error, {:bad_arg, "nothing to set"}}
  end

  @doc "Complete a session. opts: `outcome:`, `when:` \"now\" | \"after_turn\" (default), `children:` \"complete\" | \"keep\"."
  @spec complete(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def complete(nid, opts \\ []) do
    args =
      %{"node" => nid, "when" => opts[:when] || "after_turn", "children" => opts[:children] || "complete"}
      |> then(&if opts[:outcome], do: Map.put(&1, "outcome", opts[:outcome]), else: &1)

    Cmd.node_cmd(nid, "complete_session", args, opts)
  end

  @doc "Adopt a manager proposal (`pr_...`). Needs `topic:` opt."
  @spec adopt(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def adopt(pid, opts \\ []),
    do: Cmd.root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "adopted"}, opts)

  @spec resume(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def resume(nid, opts \\ []) do
    args = %{"node" => nid, "reason" => opts[:reason] || "manual"}
    args = if(opts[:idle], do: Map.put(args, "idle", true), else: args)

    with {:ok, tid} <- Read.topic_of(nid, Read.timeout(opts)),
         {:ok, id} <- Cmd.cmd(tid, nid, "resume", args, opts),
         do: await_resume(tid, id, Keyword.get(opts, :resume_wait_ms, 45_000))
  end

  @doc false
  # an explicit resume answers with its first start: a failed start is "resume failed: <reason>"
  def await_resume(tid, id, t) do
    case Cmd.safe(fn -> Polianka.Commands.await(tid, id, t) end) do
      {:ok, %{"status" => s} = c} when s in ["failed", "error", "dead", "expired", "rejected"] ->
        {:error, resume_error(c["error"])}

      {:ok, %{"data" => %{"accepted" => false} = d}} ->
        {:error, resume_error(d["error"])}

      _ ->
        {:ok, id}
    end
  end

  defp resume_error(e) do
    e = if is_binary(e), do: e, else: inspect(e)
    if String.starts_with?(e, "resume failed"), do: e, else: "resume failed: " <> e
  end

  @spec kill(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def kill(nid, opts \\ []), do: Cmd.node_cmd(nid, "kill", %{"node" => nid}, opts)

  @spec reopen(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def reopen(nid, opts \\ []) do
    args = if t = opts[:text], do: %{"node" => nid, "text" => t}, else: %{"node" => nid}
    Cmd.node_cmd(nid, "reopen_session", args, opts)
  end

  @doc "Reject a manager proposal. Needs `topic:` opt."
  @spec reject_proposal(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def reject_proposal(pid, opts \\ []),
    do: Cmd.root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "rejected"}, opts)

  @doc "Defer a manager proposal. Needs `topic:` opt."
  @spec defer_proposal(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def defer_proposal(pid, opts \\ []),
    do: Cmd.root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "deferred"}, opts)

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

        case Cmd.safe(fn -> Topic.append(tid, [ev], t) end) do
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
        "payload" => %{
          "node" => nid,
          "topic" => tid,
          "sessions" => ids,
          "name" => s["name"],
          "actor" => "human",
          "via" => "web"
        }
      }

      case Cmd.safe(fn -> Topic.append(tid, [ev], t) end) do
        {:ok, _} ->
          {:ok, %{"node" => nid, "deleted" => true, "sessions" => ids, "topic" => tid}}

        {:error, e} ->
          {:error, e}

        other ->
          {:error, other}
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
      [] ->
        nil

      [h | t] ->
        ks =
          for k <- Map.get(kids, h, []), k["archived_at"] not in [nil, ""], k["is_root"] not in [true, 1], do: k["id"]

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
    with {:ok, ev} <- Recovery.latest_event(tid, "recovery.briefing") do
      case ev do
        nil ->
          {:ok, nil}

        ev ->
          sessions =
            case Read.table(tid, "sessions", opts) do
              {:ok, l} -> Map.new(l, &{&1["id"], &1})
              _ -> %{}
            end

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

          {:ok,
           p
           |> Map.merge(%{"event_id" => ev["id"], "ts" => ev["ts"], "takeaway" => ev["takeaway"]})
           |> then(&if(p["items"], do: Map.put(&1, "items", items), else: &1))}
      end
    end
  end

  def catalog_of(%{"models" => l}) when is_list(l), do: l
  def catalog_of(%{"data" => d}), do: catalog_of(d)
  def catalog_of(%{"result" => d}), do: catalog_of(d)
  def catalog_of(_), do: nil
end
