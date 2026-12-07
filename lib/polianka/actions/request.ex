defmodule Polianka.Actions.Request do
  @moduledoc false
  # `hub_action` requests of the actions runtime: join, queue, run, or open a card; withdrawals.
  import Polianka.Actions.Ctx
  alias Polianka.Actions.{Adhoc, Cards, Decl, Grants, Landed, Runs}
  require Logger

  @keep_keys 200
  @ref_args ~w(ref sha)

  # `{:reply, reply, st}` | `{:noreply, st}` (a deploy ref first goes through the landed check)
  def request(st, from, sid, p, key) do
    # the internal "landed check passed" marker can never come from tool input
    p = if is_map(p), do: Map.drop(p, ["__landed_ok", "__old_card"]), else: p

    case key && Enum.find(st.keys, &match?([^key, _], &1)) do
      [_, "pending"] ->
        {:reply,
         {:error, "unknown",
          "this request (same idempotency key) is still in flight or was in flight when the root restarted: its outcome is not known yet, check the log (hub_action runs) before requesting again"},
         st}

      [_, reply] ->
        {:reply, decode_reply(reply), st}

      _ ->
        st = if key, do: %{st | keys: (st.keys ++ [[key, "pending"]]) |> Enum.take(-@keep_keys)}, else: st
        run_request(st, from, sid, p, key)
    end
  end

  defp canceller(%{manager: true}, _sid), do: "manager"
  defp canceller(%{name: name}, _sid), do: name
  defp canceller(_, sid), do: to_string(sid)

  # hub_action_cancel
  def cancel(st, sid, p) do
    safe(st, fn ->
      a = withdrawable!(st, sid, to_string(p["id"] || ""))
      why = String.trim(to_string(p["reason"] || ""))

      if why == "",
        do: fail!("invalid_args", "reason is required (one line; Lili sees it on the card and the requester is told)")

      st = withdraw(st, a["id"], why, canceller(who(st, sid), sid))

      {{:ok,
        %{
          text:
            "Withdrew #{a["action_req"]["summary"]} (#{a["id"]}): it did not run and its card is gone from Lili's list.",
          details: %{ask: a["id"], status: "cancelled"},
          terminate: false
        }}, st}
    end)
  end

  # the landed check finished (in its own process): the request goes on, or is refused
  def landed(st, from, sid, p, key, res) do
    {reply, st} =
      case res do
        :ok ->
          throw({:go_on, Map.put(p, "__landed_ok", true)})

        {:refused, msg} ->
          {{:error, "refused", msg}, st}

        _ ->
          {{:error, "refused",
            "deploy refused: could not check in time that #{p["args"]["ref"]} is landed on main (git was slow). Nothing ran; request it again."},
           st}
      end

    {reply, st} = settle_key(st, key, reply)
    GenServer.reply(from, reply)
    st
  catch
    {:go_on, p} -> go_on(st, from, sid, p, key)
  end

  defp go_on(st, from, sid, p, key) do
    case run_request(st, from, sid, p, key) do
      {:reply, reply, st} ->
        GenServer.reply(from, reply)
        st

      {:noreply, st} ->
        st
    end
  end

  # records mode "new": the request was written as an `adhoc` record (in its own process), or not: `:old` (mode
  # old/shadow) or a failed write go on with the old card, the failure logged (Entry E)
  def recorded(st, from, sid, p, key, res) do
    case res do
      {:ok, %Polianka.Records.Record{} = r} ->
        Logger.info("actions adhoc #{r.id}: #{r.data["summary"]} requested by #{sid} as a record")

        reply =
          {:ok,
           %{
             text:
               "Action #{r.data["summary"]} is waiting for approval (request #{r.id}). Continue other work. The outcome arrives as a message.",
             details: Polianka.Records.Requests.reply(r),
             terminate: true
           }}

        {reply, st} = settle_key(st, key, reply)
        GenServer.reply(from, reply)
        st

      other ->
        if other != :old,
          do:
            Logger.warning(
              "actions adhoc: request of #{sid} not written as a record, old card: #{inspect(other, limit: 8)}"
            )

        go_on(st, from, sid, Map.put(p, "__old_card", true), key)
    end
  end

  defp encode_reply({:ok, m}),
    do: %{
      "ok" => true,
      "text" => m.text,
      "details" => JSON.decode!(JSON.encode!(m.details)),
      "terminate" => m[:terminate] || false
    }

  defp encode_reply({:error, c, m}), do: %{"ok" => false, "code" => c, "msg" => m}

  defp decode_reply(%{"ok" => true} = r),
    do: {:ok, %{text: r["text"], details: r["details"], terminate: r["terminate"]}}

  defp decode_reply(%{"ok" => false} = r), do: {:error, r["code"], r["msg"]}
  defp decode_reply(r), do: r

  # runs the request; a deploy ref first goes through the landed check in a separate process
  # (its git calls must not block this server), and the reply then comes from handle_info
  defp run_request(st, from, sid, p, key) do
    case (try do
            {:done, safe(st, fn -> do_request(st, sid, p) end)}
          catch
            {:needs_landed, ref} -> {:check, ref}
            {:needs_record, store, c} -> {:record, store, c}
          end) do
      {:done, {reply, st}} ->
        {reply, st} = settle_key(st, key, reply)
        {:reply, reply, st}

      {:check, ref} ->
        check_landed(st, {from, sid, p, key}, ref)
        {:noreply, st}

      {:record, store, c} ->
        me = self()
        topic = st.topic

        Polianka.Bg.start("adhoc record #{c.name}", fn ->
          send(me, {:recorded, from, sid, p, key, Adhoc.submit(store, topic, c)})
        end)

        {:noreply, st}
    end
  end

  defp check_landed(st, {from, sid, p, key}, ref) do
    me = self()
    repos = (st.deps.known_repos && call(st, :known_repos, [])) || [st.repo]
    git = st.deps.git
    # up to 5 git calls of 2 s each (Defaults.git), so the budget must exceed their sum; tests set deps.landed_ms
    budget = Map.get(st.deps, :landed_ms, 12_000)

    Polianka.Bg.start("landed check #{ref}", fn ->
      t = Task.async(Landed, :landed_check, [git, repos, ref])

      res =
        case Task.yield(t, budget) || Task.shutdown(t, :brutal_kill) do
          {:ok, r} -> r
          _ -> :timeout
        end

      send(me, {:landed, from, sid, p, key, res})
    end)
  end

  defp settle_key(st, nil, reply), do: {decode_reply(encode_reply(reply)), st}

  defp settle_key(st, key, reply),
    do:
      {decode_reply(encode_reply(reply)),
       save(%{
         st
         | keys:
             Enum.map(st.keys, fn
               [^key, _] -> [key, encode_reply(reply)]
               k -> k
             end)
       })}

  defp do_request(st, sid, p) do
    explicit = if p["supersedes"], do: withdrawable!(st, sid, to_string(p["supersedes"]))["id"]
    {reply, st} = request_inner(st, sid, p)
    {:ok, out} = reply
    d = out.details
    fresh = if d[:ask] && !d[:duplicate], do: d[:ask]

    st =
      if explicit && explicit != d[:ask],
        do: withdraw(st, explicit, "superseded by #{fresh || d[:run] || d[:queued] || "a newer request"}", nil),
        else: st

    st =
      if fresh,
        do:
          Enum.reduce(stale_cards(st, sid, fresh), st, fn old, st ->
            if old["id"] == explicit,
              do: st,
              else: withdraw(st, old["id"], "superseded by newer request #{fresh} ", nil)
          end),
        else: st

    {reply, st}
  end

  defp request_inner(st, sid, p) do
    w = who(st, sid) || fail!("no_such_node", sid)
    rd = read(st)
    name = String.trim(to_string(p["name"] || ""))

    visible =
      rd.actions |> Map.values() |> Enum.filter(&Decl.mode_allowed?(&1, w.mode)) |> Enum.map(& &1.name) |> Enum.sort()

    if name == "" do
      {{:ok, list_actions_reply(visible)}, st}
    else
      dispatch(st, build_request({sid, w, rd}, name, visible, p))
    end
  end

  defp list_actions_reply(visible) do
    %{
      text:
        if(visible != [],
          do: "Available actions: #{Enum.join(visible, ", ")}.",
          else: "This topic declares no actions you can request."
        ),
      details: %{actions: visible},
      terminate: false
    }
  end

  defp build_request({sid, w, rd}, name, visible, p) do
    if rd.error, do: fail!("invalid_args", "actions: #{rd.error}")
    decl = find_decl(rd, name, visible)

    unless Decl.mode_allowed?(decl, w.mode),
      do:
        fail!(
          "refused",
          "action #{name} is not available to #{w.mode || "reviewer"} sessions (modes: #{Enum.join(decl.modes, ", ")}). Ask a session of an allowed mode."
        )

    values =
      case Decl.validate_args(decl, p["args"]) do
        {:ok, v} -> v
        {:error, es} -> fail!("invalid_args", Enum.join(es, "; "))
      end

    if decl.name == "deploy" and values["ref"] not in [nil, ""] and p["__landed_ok"] != true,
      do: throw({:needs_landed, values["ref"]})

    %{
      sid: sid,
      w: w,
      decl: decl,
      values: values,
      name: name,
      summary: Decl.summary_of(decl, values),
      why: String.trim(to_string(p["why"] || "")),
      old_card: p["__old_card"] == true
    }
  end

  defp find_decl(rd, name, visible) do
    rd.actions[name] ||
      if(rd.invalid[name],
        do: fail!("invalid_args", "action #{name} is invalid in .pi/hub.json and cannot run: #{rd.invalid[name]}"),
        else:
          fail!(
            "invalid_args",
            "no action #{name}. #{if visible != [], do: "Available: #{Enum.join(visible, ", ")}.", else: "This topic declares none."} To add one, ask Lili (a build session can propose it; she approves the edit)."
          )
      )
  end

  # what happens to a valid request: join, queue, run now, or ask Lili
  # credo:disable-for-next-line Credo.Check.Refactor.ABCSize
  defp dispatch(st, %{sid: sid, w: w, decl: decl, values: values, name: name, summary: summary} = c) do
    live = live_run(st, name)
    dup_q = Enum.find(st.queued, &(&1["name"] == name and &1["args"] == values))
    dup = Enum.find(open_cards(st, sid), &(&1["action_req"]["name"] == name and &1["action_req"]["args"] == values))
    granted = if decl.approve == "auto", do: nil, else: Grants.find_grant(st, name, values, w.mode, sid)
    self_run = decl.approve == "ask" and is_nil(granted) and manager_decides?(st, w)
    joins = (live != nil and live["args"] == values) or dup_q != nil
    # a request that runs now (auto, a standing grant, or the manager's own topic action) never waits behind an open
    # card for the same action: that stale card is superseded, so the request is not answered "already waiting"
    runs_now = not joins and (decl.approve == "auto" or not is_nil(granted) or self_run)

    st =
      if runs_now and dup,
        do: withdraw(st, dup["id"], supersede_why(granted, self_run), "manager"),
        else: st

    dup = if runs_now, do: nil, else: dup
    c = Map.put(c, :self_run, self_run)

    cond do
      live && live["args"] == values ->
        join_live(st, c, live)

      dup_q ->
        join_queued(st, c, dup_q, live)

      dup ->
        ok(
          st,
          "Action #{summary} is already waiting for #{Cards.decider(dup)} (#{dup["id"]}). Continue other work. The outcome arrives as a message.",
          %{ask: dup["id"], duplicate: true},
          true
        )

      live && (decl.approve != "ask" || granted || c.self_run) ->
        queue_behind(st, c, live, granted)

      st.held and (decl.approve == "auto" or not is_nil(granted) or c.self_run) ->
        queue_held(st, c, granted)

      decl.approve == "auto" ->
        run_auto(st, c)

      granted ->
        run_granted(st, c, granted)

      c.self_run ->
        run_self(st, c)

      true ->
        card_or_record(st, c)
    end
  end

  # a card, or (records store of the topic present, not already sent back) the records mode check and an `adhoc`
  # record, written outside this server (run_request)
  defp card_or_record(st, c) do
    case !c.old_card && Adhoc.store(st) do
      store when store not in [nil, false] -> throw({:needs_record, store, c})
      _ -> Cards.open_card(st, c.sid, c.w, c.decl, c.values, c.summary, c.why)
    end
  end

  defp me(c), do: %{"sid" => c.sid, "name" => c.w.name, "ask" => nil}

  # the topic's approval mode leaves action cards to its manager (manager_all): the manager's own request needs no card
  defp manager_decides?(st, %{manager: true}),
    do: Polianka.ApprovalMode.manager_decides?(Polianka.ApprovalMode.for_topic(Map.get(st, :topic)), "action")

  defp manager_decides?(_st, _w), do: false

  defp supersede_why(_granted, true), do: "superseded: the manager ran it directly"
  defp supersede_why(nil, _self_run), do: "superseded: it runs now"
  defp supersede_why(_granted, _self_run), do: "superseded: a standing grant covers it and it runs now"

  defp join_live(st, c, live) do
    st = put_run(st, add_requester(live, me(c))) |> save()
    ago = div(now(st) - ms_of(live["started_at"]), 1000)

    ok(
      st,
      "#{live["summary"]} is already running (started #{ago}s ago for #{live["session_name"]}). You'll get the same outcome message when it ends; continue other work or end your turn.",
      %{run: live["id"], joined: true}
    )
  end

  defp join_queued(st, c, dup_q, live) do
    st =
      %{st | queued: Enum.map(st.queued, &if(&1["id"] == dup_q["id"], do: add_requester(&1, me(c)), else: &1))}
      |> save()

    ok(
      st,
      "#{dup_q["summary"]} is already approved and queued behind #{(live && live["summary"]) || "the running " <> c.name}; it starts when that ends. You'll get a message at its start and its end.",
      %{queued: dup_q["id"], joined: true},
      true
    )
  end

  # how the run was approved, charging a grant use when a standing grant covers it
  defp approval(st, %{decl: decl, sid: sid, summary: summary} = c, granted) do
    cond do
      decl.approve == "auto" -> {"auto", st}
      granted -> {"grant #{granted}", Grants.use_grant(st, granted, sid, summary)}
      c.self_run -> {"manager", st}
    end
  end

  defp queue_behind(st, %{decl: decl} = c, live, granted) do
    if decl.approve != "auto" and !granted and !c.self_run do
      Cards.open_card(st, c.sid, c.w, decl, c.values, c.summary, c.why)
    else
      {how, st} = approval(st, c, granted)
      {q, st} = Runs.enqueue(st, c.sid, c.w, decl, c.values, c.summary, how, nil, live, nil)

      ok(
        st,
        "#{c.summary} is queued: #{live["summary"]} is running; it starts when that ends and you'll get a message at its start and its end. Continue other work.",
        %{queued: q["id"]}
      )
    end
  end

  defp queue_held(st, %{decl: decl} = c, granted) do
    {how, st} = approval(st, c, granted)
    {q, st} = Runs.enqueue(st, c.sid, c.w, decl, c.values, c.summary, how, nil, Runs.hold(), nil)

    ok(
      st,
      "#{c.summary} is queued: the root is restarting; it starts right after and you'll get a message at its start and its end. Continue other work.",
      %{queued: q["id"]}
    )
  end

  defp run_auto(st, %{decl: decl} = c) do
    {run, st} = Runs.start(st, c.sid, decl, c.values, "auto", nil, nil)

    ok(
      st,
      "Running #{c.summary} now (no approval needed). You'll get one message with the outcome (#{run["id"]}); continue other work or end your turn.",
      %{run: run["id"]}
    )
  end

  defp run_granted(st, %{decl: decl} = c, granted) do
    st = Grants.use_grant(st, granted, c.sid, c.summary)
    {run, st} = Runs.start(st, c.sid, decl, c.values, "grant #{granted}", nil, nil)

    ok(
      st,
      "Running #{c.summary} (standing grant #{granted}). You'll get one message with the outcome; continue other work or end your turn.",
      %{run: run["id"], grant: granted}
    )
  end

  # the manager's own request for an ask action of its topic: runs at once with no card; the run is audited as "manager"
  defp run_self(st, %{decl: decl} = c) do
    {run, st} = Runs.start(st, c.sid, decl, c.values, "manager", nil, nil)

    ok(
      st,
      "Running #{c.summary} now (the manager approves its topic's actions: no card). You'll get one message with the outcome (#{run["id"]}); continue other work or end your turn.",
      %{run: run["id"], approved_by: "manager"}
    )
  end

  defp withdrawable!(st, sid, id) do
    a = st.cards[id] || fail!("invalid_args", "unknown ask #{id}")

    if not (who(st, sid) || %{manager: false}).manager and a["session"] != sid,
      do: fail!("refused", "not your action request")

    if a["status"] != "open",
      do:
        fail!(
          "already_answered",
          "#{id} is already #{if a["status"] == "cancelled", do: "withdrawn", else: a["status"]}: nothing to withdraw"
        )

    a
  end

  defp withdraw(st, id, why, by) do
    case st.cards[id] do
      %{"status" => "open"} = a ->
        reason =
          "#{if by in ["manager", nil], do: "withdrawn by manager", else: "withdrawn by #{by}"}: #{trunc(why, 200)}"

        emit(st, "ask.cancelled", a["session"], %{"ask" => id, "reason" => reason}, nil)
        st = %{st | cards: Map.put(st.cards, id, Map.put(a, "status", "cancelled"))} |> save()
        req = a["action_req"]
        rsid = req["session"] || a["session"]

        if rsid && rsid != st.root_sid,
          do:
            note(
              st,
              rsid,
              "[polianka action] The manager withdrew #{req["summary"]}: #{trunc(why, 200)}. It did not run#{if String.starts_with?(why, "superseded"), do: "; a newer request replaces it"}. Don't re-request it unless that changes.",
              false
            )

        st

      _ ->
        st
    end
  end

  defp stale_cards(st, sid, new_id) do
    nr = st.cards[new_id]["action_req"]
    key = fn args -> args |> Enum.reject(fn {k, _} -> k in @ref_args end) |> Enum.sort() end
    refs = fn args -> args |> Enum.filter(fn {k, _} -> k in @ref_args end) |> Enum.sort() end

    st.cards
    |> Map.values()
    |> Enum.filter(fn a ->
      r = a["action_req"]

      a["id"] != new_id and a["status"] == "open" and r["name"] == nr["name"] and (r["session"] || a["session"]) == sid and
        key.(r["args"]) == key.(nr["args"]) and refs.(r["args"]) != refs.(nr["args"])
    end)
  end

  defp open_cards(st, sid),
    do: st.cards |> Map.values() |> Enum.filter(&(&1["status"] == "open" and &1["session"] == sid))
end
