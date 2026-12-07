defmodule Polianka.Edge.Commands.Docs do
  @moduledoc "Pure part of the edit_doc / doc_get / revert_commit / transcript_pull family (step 10)."
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Edge.Commands.Docs
  alias Polianka.Edge.Effects
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Sessions

  @doc "The session a doc command addresses: args.node, else the command's session."
  @spec session_id(map, String.t() | nil) :: String.t() | nil
  def session_id(c, sid), do: get_in(c, ["args", "node"]) || sid

  @doc "The topic of a doc command."
  @spec topic(map, map | nil) :: String.t() | nil
  def topic(c, s), do: c["topic"] || (s || %{})["topic"]

  @doc "cwd of the topic's manager or root session."
  @spec root_cwd(map, String.t() | nil) :: String.t() | nil
  def root_cwd(sessions, topic),
    do:
      Enum.find_value(Map.values(sessions), fn r ->
        (r["topic"] == topic and r["role"] in ["manager", "root"]) && r["cwd"]
      end)

  @doc "The repo a doc command works in: the edge's own, the topic root's cwd, or the session's cwd."
  @spec repo(keyword, String.t() | nil, map | nil) :: String.t() | nil
  def repo(opts, root_cwd, s), do: opts[:repo] || root_cwd || (s || %{})["cwd"]

  @doc "Normalizes the reply of a get_history call to `{:ok, messages}` or the error."
  @spec history_reply(term) :: {:ok, [term]} | term
  def history_reply({:ok, %{"messages" => ms}}), do: {:ok, ms}
  def history_reply({:ok, ms}) when is_list(ms), do: {:ok, ms}
  def history_reply({:ok, o}), do: {:ok, List.wrap(o["history"] || o[:messages])}
  def history_reply(e), do: e

  @doc "Every op this family owns."
  @spec ops() :: [String.t()]
  def ops,
    do: [
      "edit_doc",
      "doc_get",
      "revert_commit",
      "watch_ctl",
      "intent_resolve",
      "transcript_pull",
      "subagent_pull",
      "studio_undo",
      "ledger",
      "presence",
      "presence_ping"
    ]

  @doc "Apply the command (its `op` is one of `ops/0`) to the runtime state: `{reply, state}`."
  @spec apply(map, map) :: {map, map}
  def apply(%{"op" => "presence_ping"} = c, st), do: do_presence_ping("presence_ping", c, st)
  def apply(%{"op" => "presence"} = c, st), do: do_presence("presence", c, st)
  def apply(%{"op" => "ledger"} = c, st), do: do_ledger("ledger", c, st)
  def apply(%{"op" => "watch_ctl"} = c, st), do: do_watch_ctl("watch_ctl", c, st)

  def apply(%{"op" => op} = c, st)
      when op in ["edit_doc", "doc_get", "revert_commit", "intent_resolve", "transcript_pull", "subagent_pull"],
      do: do_edit_doc(op, c, st)

  def apply(%{"op" => "studio_undo"} = c, st), do: do_studio_undo("studio_undo", c, st)

  # R42 R44 R45 R49: edit_doc / doc_get, revert_commit, watch_ctl, intent_resolve, transcript_pull, subagent_pull
  defp do_edit_doc(op, c, st)
       when op in [
              "edit_doc",
              "doc_get",
              "revert_commit",
              "watch_ctl",
              "intent_resolve",
              "transcript_pull",
              "subagent_pull",
              "request_review"
            ] do
    sid = Docs.session_id(c, sid(c))
    s = row(st, sid)
    topic = Docs.topic(c, s)
    root_cwd = Docs.root_cwd(rows(st), topic)

    ctx = %{
      session: s,
      repo: Docs.repo(st.o, root_cwd, s),
      publish: fn sess, type, payload -> Effects.publish(st, sess, type, payload) end,
      send: fn id, text -> if Roots.live?(st, id), do: Effects.send_message(st, id, text) end,
      history: fn id -> Docs.history_reply(Effects.history(st, id)) end,
      subagent_pull: fn id, sub, o -> Polianka.Edge.Runtime.JobsFeed.pull(id, sub, o) end,
      watches: topic && Polianka.Edge.Runtime.Hosts.watches_name(topic),
      git: st.o[:git]
    }

    case Polianka.Root.EdgeCmds.handle(op, c, ctx) do
      {:ok, r} -> {ok(r), st}
      {:error, e} -> {err(e), st}
    end
  end

  # B28 (TS actions.ts watch_ctl): Lili clears a tripped/hard-stopped watch guard or forces a check from the web
  defp do_watch_ctl("watch_ctl", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"]) || get_in(row(st, sid(c)), ["topic"])

    case is_binary(topic) && Hosts.watches(topic) do
      hub when hub not in [nil, false] ->
        case Polianka.Watches.ctl(hub, c["args"] || %{}, %{"kind" => "human", "via" => c["via"] || "web"}) do
          {:ok, r} -> {ok(%{"state" => if(is_map(r), do: r["state"], else: r)}), st}
          {:error, e} -> {err(e), st}
          other -> {ok(%{"state" => inspect(other)}), st}
        end

      _ ->
        {err("watch_ctl: no watches for this topic"), st}
    end
  end

  # C29 (TS root.ts studio_undo / studiort.ts undo): Lili undoes a studio session's last turn
  defp do_studio_undo("studio_undo", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)

    case row(st, sid) do
      %{"cwd" => cwd} = s when is_binary(cwd) ->
        cond do
          not Sessions.studio?(s) ->
            {err("refused: not a studio session"), st}

          s["studio_open"] != nil ->
            {err("refused: busy: the session is mid-turn; undo once the turn ends"), st}

          true ->
            studio_undo_turn(c, st, s, sid, cwd, a)
        end

      _ ->
        {err("studio_undo: unknown session #{inspect(sid)}"), st}
    end
  end

  defp studio_undo_turn(c, st, s, sid, cwd, a) do
    case Effects.studio_undo(st, cwd, sid, a["force"] == true) do
      {:error, code, msg} ->
        {err("#{if code == "not_found", do: "invalid_args", else: "refused"}: #{code}: #{msg}"), st}

      {:ok, r} ->
        studio_undone(c, st, s, sid, r)
    end
  end

  defp studio_undone(c, st, s, sid, r) do
    by = c["actor"] || "human"
    name = s["name"] || sid
    nf = length(r["restored"])

    Effects.publish(st, s, "studio.turn", %{
      "op" => "undone",
      "node" => sid,
      "n" => r["n"],
      "files" => r["files"],
      "restored" => r["restored"],
      "commits_kept" => r["commits_kept"],
      "by" => by,
      "via" => c["via"],
      "takeaway" => "#{name}: turn #{r["n"]} undone (#{nf} file(s))"
    })

    msg =
      "[polianka.studio_undo] Lili undid your turn #{r["n"]}: #{Enum.join(r["restored"], ", ")} #{if nf == 1, do: "is", else: "are"} back to the text before it." <>
        if(r["commits_kept"],
          do:
            " Your commit from that turn stays in history; the checkout now has the earlier text as uncommitted edits.",
          else: ""
        ) <> " Re-read before editing again."

    if Roots.live?(st, sid), do: Effects.deliver_message(st, sid, msg)
    {ok(Map.take(r, ["n", "commits_kept", "notes"]) |> Map.put("files", r["restored"])), st}
  end

  # R8: web ledger edits (append / supersede / revert) become ledger.appended on the topic
  defp do_ledger("ledger", c, st) do
    a = c["args"] || %{}
    e = a["entry"] || %{}
    topic = c["topic"] || a["topic"] || (row(st, sid(c)) || %{})["topic"]
    by = reject_nil(%{"kind" => c["actor"] || "human", "via" => c["via"], "node" => c["node"]})
    payload = ledger_payload(a["op"], e, by, System.os_time(:millisecond))

    cond do
      not is_binary(topic) ->
        {err("ledger: topic required"), st}

      payload == nil ->
        {err("ledger: op #{inspect(a["op"])} needs an entry with text, id or kind status"), st}

      true ->
        Effects.publish(st, %{"id" => c["node"] || topic, "topic" => topic}, "ledger.appended", payload)
        st = Notes.ledger_delta(st, topic, c["node"], payload)
        {ok(%{"topic" => topic, "ledger" => payload}), st}
    end
  end

  defp ledger_payload(op, e, by, ts) do
    case {op, e} do
      {_, %{"kind" => "status"}} ->
        %{
          "kind" => "status",
          "status" =>
            reject_nil(%{"target" => e["target"], "op" => e["op"], "by" => by, "note" => e["note"], "ts" => ts})
        }

      {"revert", %{"id" => id}} ->
        %{
          "kind" => "status",
          "status" => reject_nil(%{"target" => id, "op" => "revert", "by" => by, "note" => e["note"], "ts" => ts})
        }

      {op, %{"text" => t}} when op in ["append", "supersede", nil] and is_binary(t) ->
        id = e["id"] || "L" <> Integer.to_string(ts, 36) <> Integer.to_string(:rand.uniform(1295), 36)

        %{
          "kind" => "entry",
          "entry" => reject_nil(Map.merge(e, %{"id" => id, "type" => e["type"] || "note", "by" => by, "ts" => ts}))
        }

      _ ->
        nil
    end
  end

  # TS /api/topics/{tid}/presence: forced present/away (until optional), auto clears; fed to the root prompt view
  defp do_presence("presence", c, st) do
    a = c["args"] || %{}
    tid = c["topic"] || a["topic"]

    case presence_record(c, a, tid, st) do
      {:ok, reply} -> {ok(reply), st}
      :old -> old_presence(c, a, tid, st)
    end
  end

  # records (lane D1 `presence`): in mode new the command only stores the wanted record; the hub's reconciler
  # (`Polianka.Records.Presence`) applies it through this op again, marked "from_record". Other modes: unchanged.
  defp presence_record(c, a, tid, st) do
    # the runtime's opts carry the store (Edge.Supervisor: the hub's EventStore when core runs here; nil: old)
    store = st.o[:records_store]
    state = a["state"] || "auto"

    with false <- c["from_record"] == true,
         true <- is_binary(tid) and store != nil and state in ~w(present away auto),
         true <- Polianka.Records.Switch.new?(store, "presence", tid),
         writer = if(c["actor"] in [nil, "human", "lili"], do: "lili", else: "hub"),
         {:ok, _} <- Polianka.Records.Presence.want(store, writer, tid, state, a["until"], c["via"] || "web") do
      {:ok, %{"state" => state, "until" => a["until"], "stored" => true}}
    else
      _ -> :old
    end
  rescue
    e -> Polianka.Safe.fallback(:docs_presence_record, :error, e, :old)
  end

  defp old_presence(c, a, tid, st) do
    forced = if a["state"] in ~w(present away), do: %{"state" => a["state"], "until" => a["until"]}, else: nil

    with root when is_pid(root) <- st.roots[tid] do
      Effects.put_view(st, root, %{"presence" => %{"forced" => forced, "present" => a["state"] == "present"}})
    end

    # X7: root.ts onPresenceFlip emits presence.changed (hub presence reducer, topic head pill)
    state = if forced, do: a["state"], else: "present"

    node =
      Enum.find(Map.values(rows(st)), &(&1["topic"] == tid and &1["role"] in ["manager", "root"])) ||
        %{"id" => nil, "topic" => tid}

    cause = if forced, do: "forced", else: "auto"

    Effects.publish(st, node, "presence.changed", %{
      "node" => nil,
      "state" => state,
      "cause" => cause,
      "via" => c["via"] || "web",
      "forced" => forced,
      "why" => %{"by" => "rule", "rule" => "presence:#{cause}", "summary" => "#{state} (#{cause})", "evidence" => []}
    })

    {ok(%{"state" => a["state"] || "auto", "until" => a["until"]}), st}
  end

  # TS presence model (promptsrt.ts:89-104): a web ping marks Lili present for the topic's prompts
  # (prompts_rt presence_section reads presence_ping_at, fresh for 5 min)
  defp do_presence_ping("presence_ping", c, st) do
    tid = c["topic"] || (c["args"] || %{})["topic"]

    with root when is_pid(root) <- st.roots[tid] do
      Effects.put_view(st, root, %{"presence_ping_at" => System.os_time(:millisecond)})
    end

    {ok(%{"state" => "present"}), st}
  end
end
