defmodule Polianka.Tools.Hub.Delegation do
  @moduledoc """
  `hub_delegate` and `hub_approve`: Lili's standing delegation and the checks a manager passes
  before it answers a card.
  """

  alias Polianka.Projection.{Db, Inbox}
  alias Polianka.Tools.Hub.{AccessRequests, BrokerCards, DeleteTarget, Lookup, MoveCards, NamedHost, SpecDelegation}
  alias Polianka.Tools.Hub.ActionCards
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @delegable ~w(access upload publish data_delete)

  @optional_classes ~w(build_spec action)

  @approve %{
    "start" => ~w(start cancel),
    "request" => ~w(allow deny),
    "gate" => ~w(approve reject),
    "build_spec" => ~w(approve reject),
    "action" => ~w(approve reject)
  }

  # hub_delegate (root.ts:2858): only in a turn Lili started; written to the topic settings
  @doc false
  def hub_delegate(a, ctx) do
    names = trimmed_list(a["sessions"])
    quote = lili_words(ctx, to_string(a["quote"] || ""))
    raw = trimmed_list(a["extra_paths"])
    # delegation.ts:61-64: absolute folders only, >= 3 levels deep, never home or a mount root
    extra = Enum.map(raw, &String.trim_trailing(&1, "/"))
    valid_extra = Polianka.Tools.Hub.Starts.routine_roots(raw, System.get_env("HOME"), List.wrap(ctx[:mounts]))
    hours = min(168, max(1, num(a["hours"], 24)))

    p = %{
      names: names,
      raw: raw,
      quote: quote,
      bad_extra: Enum.reject(extra, &(&1 in valid_extra)),
      unquoted: unquoted_paths(extra, raw, String.downcase(quote))
    }

    case delegate_error(a, ctx, p) do
      nil -> delegation_event(a, ctx, {names, extra, quote}, hours)
      msg -> {:error, msg}
    end
  end

  defp trimmed_list(v) do
    if(is_list(v), do: v, else: [])
    |> Enum.map(&String.trim(to_string(&1)))
    |> Enum.reject(&(&1 == ""))
  end

  # the error a delegation is refused with, or nil when it is well formed
  defp delegate_error(a, ctx, p) do
    cond do
      not root?(ctx) ->
        "hub_delegate: hub_delegate is the manager's tool"

      ctx[:actor] != "human" and not human_asked?(ctx, ~r/\S/) ->
        "hub_delegate: delegation is only created in a turn Lili started (she must say it to you). Next: ask her to tap \"Let the manager decide these\" on a card or in the topic settings."

      length(p.names) > 20 ->
        "hub_delegate: delegation.sessions: up to 20 session names"

      not (is_nil(a["extra_paths"]) or is_list(a["extra_paths"])) or length(p.raw) > 10 ->
        "hub_delegate: delegation.extra_paths: up to 10 absolute folders"

      p.bad_extra != [] ->
        "hub_delegate: delegation.extra_paths: #{hd(p.bad_extra)} must be an absolute folder at least 3 levels deep (no .., globs, ~, home or a mount root)"

      true ->
        delegate_content_error(a, ctx, p)
    end
  end

  defp delegate_content_error(a, ctx, p) do
    cond do
      p.names == [] ->
        "hub_delegate: sessions: the names of the sessions she named (a topic-wide delegation is set by her in Settings)"

      (unknown = Enum.reject(p.names, &find_session(ctx, &1))) != [] ->
        "hub_delegate: unknown session(s): #{Enum.join(unknown, ", ")}"

      p.unquoted != [] ->
        "hub_delegate: extra_paths: her quote must mention #{Enum.join(p.unquoted, ", ")} (a path she did not name is never added). Ask her which folders she means, then pass her words in quote."

      a["jobs"] == true and not Regex.match?(~r/\b(jobs?|cluster|background)\b/i, p.quote) ->
        "hub_delegate: jobs: her quote must mention jobs (background/cluster) for the delegation to cover them. Ask her, then pass her words in quote."

      Enum.reject(List.wrap(a["classes"]), &(&1 in (@delegable ++ @optional_classes))) != [] ->
        "hub_delegate: delegation.classes: any of #{Enum.join(@delegable ++ @optional_classes, ", ")}"

      true ->
        nil
    end
  end

  defp unquoted_paths(extra, raw, q) do
    Enum.zip(extra, raw)
    |> Enum.reject(fn {abs, r} ->
      r = String.trim_trailing(r, "/")

      String.contains?(q, String.downcase(abs)) or String.contains?(q, String.downcase(r)) or
        (String.length(Path.basename(abs)) >= 4 and String.contains?(q, String.downcase(Path.basename(abs))))
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp delegation_event(a, ctx, {names, extra, quote}, hours) do
    now = ms(ctx.ts)
    classes = if is_list(a["classes"]) and a["classes"] != [], do: a["classes"], else: @delegable

    d =
      %{
        "id" => "D" <> String.downcase(Integer.to_string(div(now, 1000), 36)),
        "classes" => Enum.filter(classes, &(&1 in @delegable)),
        "include" => Enum.filter(classes, &(&1 in @optional_classes)),
        "until" => iso(now + trunc_h(hours)),
        "created_at" => ctx.ts,
        "by" => "human",
        "via" => "chat",
        "sessions" => Enum.uniq(names)
      }
      |> put_if("quote", if(quote != "", do: String.slice(quote, 0, 300)))
      |> put_if("extra_paths", if(extra != [], do: Enum.uniq(extra)))
      |> put_if("jobs", if(a["jobs"] == true, do: true))

    from = Db.get(ctx.proj, "topics", ctx.topic)["settings"]["delegation"]

    ok(
      [
        ev(
          ctx,
          0,
          "topic.settings_changed",
          %{"patch" => %{"delegation" => d}, "actor" => "human", "via" => "chat", "from" => %{"delegation" => from}},
          "delegation #{d["id"]} for #{Enum.join(names, ", ")}"
        )
      ],
      "Delegation #{d["id"]} is on for #{Enum.join(names, ", ")} until #{d["until"]} (#{fmt_h(hours)} h#{if extra != [], do: "; extra paths #{Enum.join(d["extra_paths"], ", ")}", else: ""}#{if d["jobs"], do: "; jobs", else: ""}). Answer their cards with hub_approve{for: \"<session>\", option}; the bounds are checked in code and anything outside stays Lili's. She sees a chip with Undo.",
      %{"delegation" => d["id"], "sessions" => names, "until" => d["until"]}
    )
  end

  # hub_approve (root.ts:2883, guards/delegation.ts checkDelegated): the manager answers a
  # routine card under Lili's delegation; anything outside the bounds stays hers
  @doc false
  def hub_approve(a, ctx) do
    option = to_string(a["option"] || "")

    with :ok <- if(root?(ctx), do: :ok, else: {:error, "hub_approve: hub_approve is the manager's tool"}),
         {:ok, id} <- SpecDelegation.rerun_target(a) || approve_target(a, ctx),
         ask when is_map(ask) <- find_ask(ctx, id),
         {:ok, chk, d} <- approve_check(ask, option, ctx) do
      approve_answer(ctx, approve_info(ctx, ask, id, option, chk, d))
    else
      {:error, "hub_approve: " <> _ = e} -> {:error, e}
      {:error, e} -> {:error, "hub_approve: #{e}"}
    end
  end

  defp approve_info(ctx, ask, id, option, chk, d) do
    sess =
      (chk.session && Lookup.get(ctx, "sessions", chk.session)) ||
        (ask["access"]["session_name"] && find_session(ctx, ask["access"]["session_name"]))

    sid2 = sess["id"] || chk.session
    sname = sess["name"] || ask["access"]["session_name"] || node_name(ctx, ask["session"] || ask["node"])
    what = if option in ~w(reject deny cancel), do: "declined", else: "approved"

    %{
      id: id,
      option: option,
      chk: chk,
      d: d,
      sid2: sid2,
      sname: sname,
      what: what,
      summary: approve_summary(chk, ask, sname),
      undo: approve_undo(chk, what, sid2, ask),
      asker: ask["session"] || ask["node"],
      record: Polianka.Topic.NativeAnswer.ask_record(ask)
    }
  end

  defp approve_answer(ctx, r) do
    cmd = approve_command(ctx, r)

    with {:ok, _} <- job_answer(ctx, r.chk, r.id, r.option, r.asker),
         {:ok, how} <- answer_via(ctx, r, cmd) do
      ok(
        approve_events(ctx, r, how),
        "#{String.capitalize(r.what)} #{r.summary} #{under(r.d)} (#{r.chk.bounds}). Lili sees one muted line#{if r.undo, do: " and can undo it", else: ""}.",
        %{"ask" => r.id, "option" => r.option, "delegated_by" => r.d["id"], "undo" => r.undo}
      )
    else
      {:error, e} -> {:error, "hub_approve: #{e}"}
    end
  end

  # the answer the edge gets carries the card's record, as a Lili answer does: an access or action card's handler
  # then runs the grant instead of the answer going to the session as plain text
  @doc false
  def approve_command(ctx, r) do
    %{
      "op" => "answer_ask",
      "session" => r.asker,
      "topic" => ctx.topic,
      "ask" => r.id,
      "option" => r.option,
      "args" => %{"actor" => "manager", "via" => "delegation", "ask_record" => r.record}
    }
  end

  defp answer_via(ctx, %{chk: %{class: "build_spec"}} = r, _cmd), do: SpecDelegation.answer(ctx, r)
  defp answer_via(ctx, r, cmd), do: edge_cmd(ctx, r.asker, "ans:" <> ctx.key, cmd)

  defp approve_events(ctx, r, how) do
    p = %{
      "ask" => r.id,
      "option" => r.option,
      "session" => r.sid2,
      "session_name" => r.sname,
      "class" => r.chk.class,
      "kind" => r.chk.kind,
      "summary" => r.summary,
      "delegated_by" => r.d["id"],
      "actor" => "manager",
      "bounds" => r.chk.bounds,
      "undo" => r.undo,
      "what" => r.what
    }

    title = String.slice("manager #{r.what} #{r.summary} #{under(r.d)}", 0, 120)
    evs = [on(ev(ctx, 0, "approval.delegated", p, title), r.asker)]

    # no edge link: the answer is recorded on core alone
    if how == :recorded,
      do:
        evs ++
          [
            on(
              ev(ctx, 1, "ask.answered", %{
                "ask" => r.id,
                "answer" => %{"option" => r.option},
                "actor" => "manager",
                "via" => "delegation"
              }),
              r.asker
            )
          ],
      else: evs
  end

  defp approve_summary(chk, ask, sname) do
    case chk.kind do
      "start" -> "start of #{sname}"
      "request" -> "#{sname}'s access request"
      "gate" -> "#{chk.class}: #{trunc(to_string(ask["gate"]["allows"] || ask["takeaway"] || ""), 100)}"
      k -> to_string(ask["takeaway"] || k)
    end
  end

  defp approve_undo(chk, what, sid2, ask) do
    prev = if chk.kind == "request", do: ask["access"]["current"]

    cond do
      what == "declined" ->
        nil

      chk.kind == "start" and sid2 ->
        %{"op" => "kill", "args" => %{"node" => sid2}, "label" => "Undo: stop the session"}

      (chk.kind == "request" and sid2) && prev ->
        %{
          "op" => "set_access",
          "args" => %{"node" => sid2, "access" => prev},
          "label" => "Undo: restore the previous access"
        }

      true ->
        SpecDelegation.undo(chk, ask)
    end
  end

  defp approve_target(a, ctx) do
    cond do
      not blank?(a["ask"]) ->
        {:ok, a["ask"]}

      not blank?(a["for"]) ->
        who = a["for"]

        cands =
          Db.where(
            ctx.proj,
            "asks",
            &(&1["topic"] == ctx.topic and &1["status"] == "open" and
                to_string(&1["irreversible_class"]) in ~w(access jobs upload publish data_delete build_spec action) and
                (&1["access"]["session_name"] == who or node_name(ctx, &1["session"] || &1["node"]) == who))
          )

        case cands do
          [one] ->
            {:ok, one["id"]}

          [] ->
            {:error, "hub_approve: #{who} has no open card"}

          many ->
            {:error,
             "hub_approve: #{who} has #{length(many)} open cards (#{Enum.map_join(many, ", ", & &1["id"])}): give the ask id"}
        end

      true ->
        {:error, "hub_approve: unknown ask "}
    end
  end

  @doc """
  A session under an active delegation opened a card the manager may answer (TS root.ts
  wakeForDelegatedCard, guards/delegation.ts delegatedWakeOption): wake the manager with the card
  id so it can hub_approve at once. Only for cards hub_approve would accept; one wake per card
  (the delivery key is the ask id). Returns `{:ok, "msg:" <> key}`, `{:error, :no_host}` (no host connected yet),
  `{:error, :not_wakeable}`, or `{:error, reason}`.
  """
  def wake_for_delegated_card(proj, topic, ask, now) do
    trow = Db.get(proj, "topics", topic)
    host = trow["host"]

    ctx = %{
      proj: proj,
      topic: topic,
      ts: now,
      key: Polianka.Topic.CardWake.card_key(ask["id"]),
      session: nil,
      edge: if(is_binary(host) and host != "", do: host)
    }

    root = trow["root_session"]

    with true <- is_binary(ask["id"]) and is_binary(root) and not truthy?(ask["reopened"]),
         false <- ask["session"] == root and ask["irreversible_class"] != "access",
         false <- MoveCards.lili_only?(ask),
         {d, opt} when is_binary(opt) <- wake_option(ask, ctx) do
      case deliver(ctx, root, "follow_up", wake_line(ctx, ask, d, opt)) do
        {:ok, :queued_no_host} -> {:error, :no_host}
        {:ok, _} -> {:ok, "msg:" <> ctx.key}
        {:error, e} -> {:error, e}
      end
    else
      _ -> {:error, :not_wakeable}
    end
  end

  defp wake_line(ctx, ask, d, opt) do
    acc = ask["access"] || %{}

    who =
      wake_text(acc["session_name"]) || wake_text(node_name_or_nil(ctx, ask["session"])) || wake_text(ask["session"]) ||
        "a session"

    kind =
      case acc["op"] do
        "request" -> "access request"
        "start" -> "start card"
        _ -> "#{wake_text(ask["irreversible_class"])} card"
      end

    "• #{who}: #{kind} #{ask["id"]} is open #{under(d)}: #{String.slice(wake_text(ask["takeaway"]) || "", 0, 140)} — answer it with hub_approve{ask: \"#{ask["id"]}\", option: \"#{opt}\"} (or decline)"
  end

  defp under(%{"id" => "project root"}), do: "inside the approved project roots"
  defp under(%{"id" => "spec review"}), do: "as the topic manager's call"
  defp under(%{"id" => "topic grant"}), do: "under the topic's approval mode"
  defp under(%{"id" => "outside bounds"}), do: "outside your bounds"
  defp under(d) when is_map(d), do: "under delegation #{wake_text(d["id"]) || "?"}"
  defp under(_), do: "under a delegation"

  # the refusal reason a card carries when it is past the manager's bounds (access or broker card)
  defp refusal_of(ask), do: ask["refusal"] || get_in(ask, ["access", "refusal"])

  # card fields may hold maps (a structured takeaway or name): never crash String.Chars on them
  @doc false
  def wake_text(nil), do: nil
  def wake_text(v) when is_binary(v), do: v
  def wake_text(v) when is_atom(v) or is_number(v), do: to_string(v)
  def wake_text(%{"text" => t}) when is_binary(t), do: t
  def wake_text(%{"name" => t}) when is_binary(t), do: t
  def wake_text(v), do: inspect(v, limit: 5)

  # a session's routed card goes to the manager with its in-grant option (allow, or once for a job);
  # when the grant no longer covers it, the routine wake applies (Lili's delegation, project roots)
  defp wake_option(ask, ctx) do
    case SpecDelegation.check(ask, "approve", ctx) do
      {:ok, _, d} -> {d, "approve"}
      {:error, nil} -> wake_option_manager(ask, ctx)
      {:error, _} -> nil
    end
  end

  defp wake_option_manager(ask, ctx) do
    if Inbox.manager_routed?(ask) do
      opt = wake_opt(ask)

      case check_card(ask, opt, ctx) do
        {:ok, _} ->
          {%{"id" => "topic grant"}, opt}

        _ ->
          # out of the manager's bounds: the manager is woken to decline it, never to allow it
          if refusal_of(ask),
            do: {%{"id" => "outside bounds"}, decline_option(ask)},
            else: wake_option_routine(ask, ctx)
      end
    else
      wake_option_routine(ask, ctx)
    end
  end

  # the option the manager's wake names for a card it may answer inside its bounds
  defp wake_opt(ask) do
    cond do
      to_string(ask["irreversible_class"]) in ~w(jobs publish upload data_delete) -> "once"
      failed_start?(ask) -> "retry"
      (ask["access"] || %{})["op"] == "start" -> "start"
      to_string(ask["irreversible_class"]) == "action" or (ask["access"] || %{})["op"] == "project_roots" -> "approve"
      true -> "allow"
    end
  end

  # the card's own decline option (cancel, reject or deny) that the manager's wake names
  defp decline_option(ask) do
    ids = for %{"id" => id} <- ask["options"] || [], do: id
    Enum.find(~w(cancel reject deny stop), "deny", &(&1 in ids))
  end

  # a start that failed and waits for Retry or Stop (its access card carries the failure)
  defp failed_start?(ask) do
    acc = ask["access"] || %{}
    acc["op"] == "start" and not is_nil(acc["failed"])
  end

  defp wake_option_routine(ask, ctx) do
    case active_delegation(ctx) do
      d when is_map(d) ->
        {d, delegated_wake_option(ask, d, ctx)}

      _ ->
        opt = if (ask["access"] || %{})["op"] == "request", do: "allow", else: "start"
        if match?({:ok, _}, check_rooted(ask, opt, ctx)), do: {%{"id" => "project root"}, opt}, else: nil
    end
  end

  defp delegated_wake_option(ask, d, ctx) do
    cls = to_string(ask["irreversible_class"] || "")

    kind =
      cond do
        cls == "access" -> if (ask["access"] || %{})["op"] == "request", do: "request", else: "start"
        cls in ~w(build_spec action) -> cls
        true -> "gate"
      end

    opt = List.first(@approve[kind] || [])
    if opt && match?({:ok, _}, check_delegated(ask, opt, d, ctx)), do: opt
  end

  defp active_delegation(ctx) do
    d = Db.get(ctx.proj, "topics", ctx.topic)["settings"]["delegation"]
    if is_map(d) and d["by"] == "human" and is_binary(d["until"]) and ms(d["until"]) > ms(ctx.ts), do: d
  end

  defp refuse(why),
    do:
      {:error,
       "not delegated: #{why}. This card stays Lili's: leave it on her list (don't work around it); tell her only if it blocks something."}

  # guards/delegation.ts checkDelegated; access approvals need the routine-access bounds, which
  # are not ported, so they stay Lili's (declines are always in bounds)
  defp check_delegated(_ask, _opt, nil, _ctx),
    do: refuse("no delegation is active for this topic (Lili can allow one on a card or in Settings)")

  defp check_delegated(ask, opt, d, ctx) do
    cls = to_string(ask["irreversible_class"] || "")
    gate = ask["gate"] || %{}
    acc = ask["access"] || %{}
    who = Enum.reject([acc["session_name"], node_name_or_nil(ctx, acc["session"] || ask["session"])], &is_nil/1)
    sessions = d["sessions"] || []
    include = d["include"] || []
    classes = d["classes"] || []

    cond do
      ask["status"] != "open" ->
        refuse("that ask is not open")

      String.starts_with?(opt, "grant_") or gate["proposal"] ->
        refuse("standing grants are only ever created by Lili's own tap")

      sessions != [] and not Enum.any?(who, &(&1 in sessions)) ->
        refuse("this delegation covers only #{Enum.join(sessions, ", ")}")

      cls == "access" ->
        delegated_access(opt, acc, classes)

      cls in @optional_classes ->
        delegated_optional(ask, opt, cls, include)

      cls in ~w(upload publish data_delete) ->
        delegated_gate(ask, opt, cls, {ctx, classes, sessions != []})

      true ->
        refuse("#{if cls == "", do: "this kind of", else: cls} card is not delegable")
    end
  end

  defp delegated_access(opt, acc, classes) do
    kind = if acc["op"] == "request", do: "request", else: "start"

    cond do
      "access" not in classes ->
        refuse("access cards are not in the delegation")

      opt not in @approve[kind] ->
        refuse(
          "on a #{kind} card the manager may answer #{Enum.join(@approve[kind], " or ")} (edits and other options are Lili's)"
        )

      opt in ~w(cancel deny) ->
        chk(kind, "declining is always within bounds", "access", acc["session"])

      true ->
        refuse(
          "outside the bounds: the access bounds check is not available on this host, so access approvals stay Lili's"
        )
    end
  end

  defp delegated_optional(ask, opt, cls, include) do
    cond do
      cls not in include ->
        refuse(
          "#{if cls == "build_spec", do: "spec approval", else: "actions (deploy)"} stay Lili's unless she adds them to the delegation"
        )

      opt not in @approve[cls] ->
        refuse("only #{Enum.join(@approve[cls], " or ")}")

      true ->
        chk(cls, "added by Lili to the delegation", cls, ask["session"])
    end
  end

  defp delegated_gate(ask, opt, cls, {ctx, classes, scoped?}) do
    gate = ask["gate"] || %{}
    sid = ask["session"]
    s = sid && Lookup.get(ctx, "sessions", sid)
    task = String.downcase(to_string(s["prompt"] || s["task_excerpt"] || ""))

    cond do
      cls not in classes ->
        refuse("#{cls} cards are not in the delegation")

      not truthy?(gate["fingerprint"]) ->
        refuse("not a gate card")

      (gate["policy_ids"] || []) != [] or gate["check"] == "policy" ->
        refuse("protected by a policy: only Lili decides")

      "tracked_code" in (gate["classes"] || []) ->
        refuse("tracked code is never delegated")

      opt not in @approve["gate"] ->
        refuse("on a gate card the manager may answer approve or reject (never always-allow, never \"never\")")

      opt == "reject" ->
        chk("gate", "declining is always within bounds", cls, sid)

      s == nil ->
        refuse("the asking session is gone")

      cls in ~w(upload publish) ->
        gate_hosts(gate, task, cls, sid)

      true ->
        gate_delete(gate, s, task, cls, sid, ctx, scoped?)
    end
  end

  # a live delegation first; else (option C) a routine card inside the topic's approved project roots
  # project roots and topic-wide access are the manager's when routed to it (inside its bounds); an unrouted card stays Lili's
  defp approve_check(%{"access" => %{"op" => "project_roots"}} = ask, opt, ctx) do
    if Inbox.manager_routed?(ask),
      do: approve_check_topic(ask, opt, ctx),
      else: {:error, "hub_approve: project roots are Lili's to approve (she answers that card herself)"}
  end

  defp approve_check(%{"access" => %{"op" => "topic_grant"}} = ask, opt, ctx) do
    if Inbox.manager_routed?(ask),
      do: approve_check_topic(ask, opt, ctx),
      else: {:error, "hub_approve: topic-wide access is Lili's to approve (she answers that card herself)"}
  end

  # only Lili starts a session; withdrawing a start nobody needs is always the manager's
  defp approve_check(%{"access" => %{"op" => "start"}} = ask, opt, ctx) do
    cond do
      not Inbox.start_card?(ask) ->
        approve_check_any(ask, opt, ctx)

      opt in ~w(cancel deny reject) ->
        {:ok, chk} = chk("start_cancel", "a start nobody needs", "access", ask["session"])
        {:ok, chk, %{"id" => "start cancel"}}

      true ->
        {:error, "hub_approve: only Lili starts a session, from its start card (cancel is yours if it is not needed)"}
    end
  end

  defp approve_check(ask, opt, ctx), do: approve_check_any(ask, opt, ctx)

  defp approve_check_any(ask, opt, ctx) do
    case SpecDelegation.check(ask, opt, ctx) do
      {:error, nil} -> approve_check_topic(ask, opt, ctx)
      done -> done
    end
  end

  defp approve_check_topic(ask, opt, ctx) do
    case check_card(ask, opt, ctx) do
      {:ok, chk} -> {:ok, chk, %{"id" => "topic grant"}}
      {:error, nil} -> approve_check_routine(ask, opt, ctx)
      {:error, why} -> {:error, why}
    end
  end

  defp check_card(%{"irreversible_class" => "action"} = ask, opt, ctx), do: ActionCards.check(ask, opt, ctx)
  defp check_card(ask, opt, ctx), do: check_topic(ask, opt, ctx)

  defp approve_check_routine(ask, opt, ctx) do
    case check_delegated(ask, opt, active_delegation(ctx), ctx) do
      {:ok, chk} ->
        {:ok, chk, active_delegation(ctx)}

      {:error, deleg} ->
        case check_rooted(ask, opt, ctx) do
          {:ok, chk} -> {:ok, chk, %{"id" => "project root"}}
          {:error, nil} -> {:error, deleg}
          {:error, why} -> refuse(why)
        end
    end
  end

  # a request, job or action card the approval mode leaves to the manager; {:error, nil}: not such a card.
  defp check_topic(%{"access" => %{"op" => "topic_move"}} = ask, opt, ctx) do
    with :ok <- MoveCards.check(ask, opt, ctx), do: chk("topic_move", "Lili's topic access", "access", ask["session"])
  end

  defp check_topic(ask, opt, ctx) do
    cls = to_string(ask["irreversible_class"] || "")

    cond do
      not Inbox.manager_routed?(ask) ->
        {:error, nil}

      ask["status"] != "open" ->
        {:error, "that card is not open"}

      opt in ~w(deny cancel reject) ->
        chk(
          if(cls in BrokerCards.classes(), do: cls, else: "request"),
          "declining is always within bounds",
          cls,
          ask["session"] || ask["node"]
        )

      cls in BrokerCards.classes() ->
        BrokerCards.check(ask, cls, opt, ctx)

      # a failed start: the manager may retry it or stop it
      failed_start?(ask) and opt in ~w(retry stop) ->
        chk("start", "the manager may retry or stop a failed start", "access", nil)

      (ask["access"] || %{})["op"] in ~w(request topic_grant project_roots start settings) ->
        check_topic_access(ask, opt, ctx)

      # a card past the manager's bounds (a fix diff, an undone spec): only its decline option works
      refusal_of(ask) != nil ->
        {:error, "#{refusal_of(ask)}: the manager may only decline this card"}

      true ->
        {:error, nil}
    end
  end

  # the manager may allow an access card inside its bounds (no broad write, broad root or Plan off) and may only
  # decline it past them; a start card has no session of its own until it runs
  defp check_topic_access(ask, opt, ctx) when opt in ~w(allow approve start) do
    acc = ask["access"] || %{}
    sid = if acc["op"] == "start", do: nil, else: acc["session"] || ask["session"]
    me = sid && Lookup.get(ctx, "sessions", sid)

    cond do
      acc["op"] == "request" and me == nil ->
        {:error, "that session is gone"}

      not AccessRequests.manager_routes?(ctx) ->
        {:error, "the topic's approval mode leaves this access card to Lili: leave it on her list"}

      true ->
        chk(acc["op"] || "request", "the topic's approval mode lets the manager decide access", "access", sid)
    end
  end

  defp check_topic_access(_ask, _opt, _ctx),
    do:
      {:error,
       "on an access card the topic's approval mode leaves to the manager, the manager may allow it (allow, approve or start) or decline it"}

  # runs an approved job, publish, upload or delete with the answer Lili's card would send (approver: manager)
  defp job_answer(ctx, %{class: cls}, id, option, asker) when cls in ~w(jobs publish upload data_delete) do
    c = %{"op" => "broker_answer", "ask" => id, "option" => option, "approver" => "manager", "session" => asker}

    case edge_cmd(ctx, asker, "bro:" <> id, c) do
      {:ok, :recorded} ->
        case Polianka.Broker.Glue.answer(Polianka.Broker, id, "manager", option) do
          {:error, e} -> {:error, "the job could not be answered: #{inspect(e)}"}
          _ -> {:ok, :recorded}
        end

      other ->
        other
    end
  end

  defp job_answer(_ctx, _chk, _id, _option, _asker), do: {:ok, :none}

  # routine = an access request/start card whose access stays inside the approved roots (writes,
  # commit; no data areas, network or jobs). Irreversible classes (upload, publish, data_delete),
  # spec approval stays Lili's, and so do action cards the approval mode keeps from the manager. {:error, nil}: roots
  # do not apply here (the delegation's refusal is shown).
  defp check_rooted(ask, opt, ctx) do
    {roots, base} = AccessRequests.topic_roots(ctx)
    acc = ask["access"] || %{}

    cond do
      ask["status"] != "open" or ask["irreversible_class"] != "access" ->
        {:error, nil}

      true ->
        kind = if acc["op"] == "request", do: "request", else: "start"

        res =
          if kind == "request",
            do:
              Polianka.ProjectRoots.routine_add(acc["add"] || %{}, roots, base,
                commit: acc["current"]["commit"] == true
              ),
            else: Polianka.ProjectRoots.routine_access(acc["proposed"], roots, base)

        cond do
          roots == [] and not match?({:ok, _}, res) ->
            {:error, nil}

          opt not in @approve[kind] ->
            {:error,
             "on a #{kind} card the manager may answer #{Enum.join(@approve[kind], " or ")} (edits and other options are Lili's)"}

          opt in ~w(cancel deny) ->
            chk(kind, "declining is always within bounds", "access", acc["session"])

          match?({:ok, _}, res) ->
            chk(kind, elem(res, 1), "access", acc["session"])

          true ->
            {:error, "outside the project roots: #{elem(res, 1)}"}
        end
    end
  end

  defp chk(kind, bounds, cls, sid), do: {:ok, %{kind: kind, bounds: bounds, class: cls, session: sid}}

  # used hosts (answered gate cards, grants) are not projected here: only the task's names count
  defp gate_hosts(gate, task, cls, sid) do
    sc = gate["grant_scope"] || %{}
    dests = Enum.map((sc["hosts"] || []) ++ (sc["remotes"] || []), &String.downcase(to_string(&1)))

    cond do
      sc["any"] ->
        refuse("no destination is named on this card (any host): only Lili decides")

      dests == [] ->
        refuse("no destination host or remote on the card")

      (bad = Enum.reject(dests, &NamedHost.named?(task, &1))) != [] ->
        refuse("#{Enum.join(bad, ", ")} is not a host this session already used or its task names")

      true ->
        chk("gate", "destinations already used or named in the task: #{Enum.join(dests, ", ")}", cls, sid)
    end
  end

  # TS R6: a session-scoped delegation also accepts targets inside the session's approved
  # access write/data_write globs, and dynamic targets only when the session is sandboxed
  defp scoped_ok?(t, s, root) do
    acc = if is_map(s["access"]), do: s["access"], else: %{}
    globs = Enum.map(List.wrap(acc["write"]) ++ List.wrap(acc["data_write"]), &to_string/1)
    rel = t |> String.replace_prefix(root <> "/", "") |> String.replace_prefix("./", "")

    cond do
      t == "(unknown)" or String.contains?(t, ["$", "`"]) ->
        s["sandbox"] == "on" or s["sandbox_state"] == "on" or (is_map(s["sandbox"]) and s["sandbox"]["state"] == "on")

      true ->
        Enum.any?(globs, fn gl ->
          gl = String.replace_prefix(gl, "./", "")
          Polianka.Tools.Files.glob_match(rel, gl) or Polianka.Tools.Files.glob_match(t, gl)
        end)
    end
  end

  # absolute paths named in the (lowercased) task text; a delete target must lie inside one
  @doc false
  def task_paths(task) do
    Regex.scan(~r/(?<![\w.~])\/[^\s"'`,;()<>\[\]{}]+/, to_string(task))
    |> Enum.map(fn [p] -> String.trim_trailing(p, ".") |> String.trim_trailing("/") end)
    |> Enum.filter(&(&1 != "" and not Polianka.PathSafe.dotdot?(&1)))
  end

  # the session's scratch dir, its worktrees and /tmp
  defp own_delete_dirs(s, root, sid, ctx) do
    wts =
      Db.where(ctx.proj, "worktrees", &(&1["topic"] == ctx.topic and &1["node"] == sid))
      |> Enum.map(& &1["path"])
      |> Enum.reject(&is_nil/1)

    Enum.reject([s["scratch_dir"] && "#{root}/#{s["scratch_dir"]}"], &is_nil/1) ++ wts ++ ["/tmp"]
  end

  defp gate_delete(gate, s, task, cls, sid, ctx, scoped) do
    targets = Enum.map(gate["targets"] || [], &to_string/1)
    root = String.trim_trailing(Db.get(ctx.proj, "topics", ctx.topic)["folder"] || ctx.cwd || "", "/")

    own = own_delete_dirs(s, root, sid, ctx)
    named = task_paths(task)
    scoped_ok = fn t -> scoped and not Polianka.PathSafe.dotdot?(t) and scoped_ok?(t, s, root) end
    bad = Enum.reject(targets, &(scoped_ok.(&1) or DeleteTarget.ok?(&1, own, named)))

    cond do
      targets == [] -> refuse("the card names no paths")
      bad != [] -> refuse("#{hd(bad)} is not inside the session's scratch dir or worktree, nor named in its task")
      true -> chk("gate", "deletes inside the session's own scratch/worktree or named in its task", cls, sid)
    end
  end
end
