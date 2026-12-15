defmodule PoliankaWeb.Actions.Sessions do
  @moduledoc """
  Session-level actions: send, abort, answer an ask, model, complete, resume, archive and delete.
  """
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Projection.SessionNames
  alias Polianka.Topic
  alias PoliankaWeb.Actions.Access
  alias PoliankaWeb.Actions.Cmd
  alias PoliankaWeb.Read
  alias PoliankaWeb.Read.Select
  alias PoliankaWeb.ReportLive.Model.Feed

  @archivable ~w(complete stopped)

  @doc "Send text. `mode:` :send (prompt, steers when streaming) | :steer | :follow_up. A completed session is reopened with the text."
  @spec send(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def send(nid, text, opts \\ []) when is_binary(text) do
    with {:ok, s} <- Read.node(nid, opts) do
      if String.trim(text) != "", do: PoliankaWeb.TopicTouch.touch(s["topic"])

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
    touch(opts)

    case machine_topic(opts) do
      nil -> answer_here(aid, answer, opts)
      tid -> unwrap(MachinePages.call(tid, {:answer, aid, answer, Keyword.drop(opts, [:topic, :node])}))
    end
  end

  # On a machine serving a topic's pages (`Polianka.Machine.Pages`) this BEAM holds only a stale copy of the topic:
  # the answer runs in the topic's node, which reads the ask and records `ask.answered` from its own store.
  defp machine_topic(opts) do
    case {opts[:topic], opts[:node]} do
      {tid, _} when is_binary(tid) -> Select.machine_topic(tid)
      {_, nid} when is_binary(nid) -> Select.machine(nid)
      _ -> nil
    end
  end

  # Lili answered a card in this topic: it moves up in her sidebar (PoliankaWeb.TopicTouch)
  defp touch(opts) do
    if is_binary(opts[:topic]),
      do: PoliankaWeb.TopicTouch.touch(opts[:topic]),
      else: PoliankaWeb.TopicTouch.touch_node(opts[:node])
  end

  defp unwrap({:ok, res}), do: res
  defp unwrap(err), do: err

  @doc false
  def answer_here(aid, answer, opts) do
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

  # a broker card (hub_run_approved): once | once_lift | topic24 approve the run, deny drops it; the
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

  @doc """
  Lili picks another option for a choice a session made for her (table card). Appends one
  `card.choice_picked` and sends the session one message to switch; the command id is keyed on
  the choice and option, so a repeated tap sends nothing new. Returns `{:ok, cmd_id}`.
  """
  @spec pick_choice(String.t(), String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def pick_choice(nid, cid, option, opts \\ [])

  def pick_choice(nid, cid, option, opts) when is_binary(cid) and is_binary(option) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Read.topic_of(nid, t),
         {:ok, c} <- card_choice(tid, nid, cid, opts),
         :ok <- if(option in (c["options"] || []), do: :ok, else: {:error, {:bad_arg, "not one of the options"}}),
         {:ok, _} <- picked(tid, nid, c, option, t) do
      msg =
        ~s(Lili picked "#{option}" for your choice "#{c["text"]}" \(you had chosen "#{c["chosen"]}"\). ) <>
          "Switch to it and redo what depended on it."

      send(nid, msg, Keyword.merge(opts, mode: :follow_up, idem_key: "pick:#{nid}:#{cid}:#{option}"))
    end
  end

  def pick_choice(_, _, _, _), do: {:error, {:bad_arg, "choice and option are text"}}

  @doc """
  Lili picks one version of a claim (the Pick button in the claim popup's Revisions): `claim.picked`
  on the claim's newest version and one message to its session to redo what depended on it (one per
  claim and version). `rid` is any version's result id; `opts[:topic]` (or `opts[:node]`) names the topic.
  """
  @spec pick_version(String.t(), pos_integer, keyword) :: {:ok, term} | {:error, term}
  def pick_version(rid, v, opts \\ [])

  def pick_version(rid, v, opts) when is_binary(rid) and is_integer(v) and v > 0 do
    with {:ok, tid} <- pick_topic(opts) do
      opts = Keyword.put(opts, :topic, tid)

      case machine_topic(opts) do
        nil -> pick_version_here(rid, v, opts)
        mt -> unwrap(MachinePages.call(mt, {:pick_version, rid, v, Keyword.drop(opts, [:topic, :node])}))
      end
    end
  end

  def pick_version(_, _, _), do: {:error, {:bad_arg, "a claim id and a version number"}}

  defp pick_topic(opts) do
    cond do
      is_binary(opts[:topic]) -> {:ok, opts[:topic]}
      is_binary(opts[:node]) -> Read.topic_of(opts[:node], Read.timeout(opts))
      true -> {:error, {:bad_arg, "the claim's topic or session"}}
    end
  end

  @doc false
  def pick_version_here(rid, v, opts) do
    t = Read.timeout(opts)
    tid = opts[:topic]

    with {:ok, rows} <- Read.table(tid, "results", opts),
         {:ok, head} <- claim_head(rows, rid),
         :ok <- if(v <= length(head["older"]) + 1, do: :ok, else: {:error, {:bad_arg, "no such version"}}) do
      if get_in(head, ["picked", "v"]) == v, do: {:ok, :already}, else: version_picked(tid, head, v, opts, t)
    end
  end

  defp claim_head(rows, rid) do
    rows
    |> Feed.heads()
    |> Enum.find(fn h -> h["id"] == rid or Enum.any?(h["older"], &(&1["id"] == rid)) end)
    |> case do
      nil -> {:error, :not_found}
      h -> {:ok, h}
    end
  end

  defp version_picked(tid, head, v, opts, t) do
    nid = head["node"]
    payload = %{"result" => head["id"], "v" => v, "by" => "lili"}

    with {:ok, _} <- card_event(tid, nid, "claim.picked", payload, t, "control") do
      msg =
        ~s(Lili picked v#{v} of your claim "#{Feed.claim_of(head).title}". Use that version and redo what depended on it.)

      send(nid, msg, Keyword.merge(opts, mode: :follow_up, idem_key: "pick:#{head["id"]}:#{v}"))
    end
  end

  @doc "Lili edits a session's brief on its table card (kept in the brief history, by lili)."
  @spec edit_brief(String.t(), String.t(), keyword) :: {:ok, map} | {:error, term}
  def edit_brief(nid, text, opts \\ [])

  def edit_brief(nid, text, opts) when is_binary(text) do
    t = Read.timeout(opts)
    text = text |> String.replace(~r/\s+/, " ") |> String.trim()

    cond do
      text == "" ->
        {:error, {:bad_arg, "empty brief"}}

      String.length(text) > 600 ->
        {:error, {:bad_arg, "brief over 600 chars"}}

      true ->
        with {:ok, tid} <- Read.topic_of(nid, t),
             {:ok, _} <- card_event(tid, nid, "card.brief_set", %{"text" => text, "by" => "lili"}, t),
             do: {:ok, %{"node" => nid, "brief" => text}}
    end
  end

  def edit_brief(_, _, _), do: {:error, {:bad_arg, "brief is text"}}

  @doc """
  Lili renames a session (session menu, sidebar row menu). One `session.renamed` event; the id, folders and
  branches stay and the old name keeps reaching it. Errors are readable text (`Polianka.Projection.SessionNames.error_text/1`).
  Returns `{:ok, %{"node", "name", "from"}}`.
  """
  @spec rename_session(String.t(), String.t(), keyword) :: {:ok, map} | {:error, String.t()}
  def rename_session(nid, name, opts \\ []), do: rename(nid, {:rename, name}, opts)

  @doc "Undo the newest rename of a session that is not undone yet (it goes back to the name before)."
  @spec undo_session_rename(String.t(), keyword) :: {:ok, map} | {:error, String.t()}
  def undo_session_rename(nid, opts \\ []), do: rename(nid, :undo, opts)

  defp rename(nid, what, opts) do
    t = Read.timeout(opts)

    res =
      with {:ok, tid} <- Read.topic_of(nid, t),
           {:ok, sessions} <- Read.table(tid, "sessions", opts),
           {:ok, names} <- Read.table(tid, "session_names", opts),
           %{} = s <- Enum.find(sessions, &(&1["id"] == nid)) || {:error, :not_found},
           :ok <- if(s["is_root"] in [1, true], do: {:error, :root}, else: :ok),
           {:ok, to, undo_of} <- SessionNames.target(what, sessions, names, nid) do
        p = rename_payload(s["name"], to, undo_of)

        with {:ok, _} <- card_event(tid, nid, "session.renamed", p, t, "control"),
             do: {:ok, %{"node" => nid, "name" => to, "from" => s["name"]}}
      end

    case res do
      {:error, r} -> {:error, SessionNames.error_text(r)}
      other -> other
    end
  end

  defp rename_payload(from, to, undo_of) do
    p = %{
      "from" => from,
      "to" => to,
      "by" => "lili",
      "rid" => "rn_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    }

    if undo_of, do: Map.put(p, "undo_of", undo_of), else: p
  end

  defp card_choice(tid, nid, cid, opts) do
    with {:ok, rows} <- Read.table(tid, "session_cards", opts) do
      row = Enum.find(rows, &(&1["sid"] == nid)) || %{}

      Enum.find(row["choices"] || [], {:error, :not_found}, &(&1["cid"] == cid))
      |> then(&if(is_map(&1), do: {:ok, &1}, else: &1))
    end
  end

  defp picked(_tid, _nid, %{"picked" => %{"option" => o}}, o, _t), do: {:ok, :already}

  defp picked(tid, nid, c, o, t),
    do: card_event(tid, nid, "card.choice_picked", %{"cid" => c["cid"], "option" => o, "by" => "lili"}, t)

  defp card_event(tid, nid, type, payload, t, class \\ "behavior") do
    ev = %{"type" => type, "node" => nid, "class" => class, "payload" => Map.put(payload, "sid", nid)}

    case Cmd.safe(fn -> Topic.append(tid, [ev], t) end) do
      {:ok, _} = ok -> ok
      {:error, e} -> {:error, e}
      other -> {:error, other}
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

  def catalog_of(%{"models" => l}) when is_list(l), do: l
  def catalog_of(%{"data" => d}), do: catalog_of(d)
  def catalog_of(%{"result" => d}), do: catalog_of(d)
  def catalog_of(_), do: nil
end
