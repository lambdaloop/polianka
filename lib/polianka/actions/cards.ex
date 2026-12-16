defmodule Polianka.Actions.Cards do
  @moduledoc false
  # Action cards: opening one, and what Lili's answer does.
  import Polianka.Actions.Ctx
  alias Polianka.Actions.{Adhoc, Decl, Grants, Runs}

  @answer_options ~w(approve grant_session grant_24h grant_topic grant_all_24h grant_all_7d grant_all_topic approve_grant reject)
  @action_options [
    %{"id" => "approve", "label" => "Approve", "consequence" => "runs now, outside the sandbox"},
    %{"id" => "reject", "label" => "Reject", "consequence" => "does not run; the requester is told"}
  ]
  @grant_options [
    %{
      "id" => "grant_topic",
      "label" => "Allow for this topic",
      "consequence" => "always allow this for the whole topic until you revoke it"
    }
  ]
  # all-actions grants (scope.actions ["*"]): Lili lets the manager run every action of the topic without a tap
  @all_grant_options [
    %{
      "id" => "grant_all_topic",
      "label" => "All actions · until revoked",
      "consequence" => "let the manager run every action of this topic without asking until you revoke it"
    }
  ]

  @doc "Options an action card accepts."
  def answer_options, do: @answer_options

  # Lili's answer to an open card: `{reply, st}`
  def answer(st, id, ans) do
    ans = Map.merge(%{"by" => nil, "via" => nil}, ans)

    case st.cards[id] do
      # TS asks.ts:393: Lili, or the manager under her delegation (bounds checked by hub_approve)
      %{"status" => "open"}
      when not (:erlang.map_get("by", ans) == "human" or
                    (:erlang.map_get("by", ans) == "manager" and :erlang.map_get("via", ans) == "delegation")) ->
        {{:error, :not_human}, st}

      %{"status" => "open"}
      when not is_map_key(ans, "option") or :erlang.map_get("option", ans) not in @answer_options ->
        {{:error, :unknown_option}, st}

      # a card of an `adhoc` request record: approve or reject only, and the answer is a decision written on the
      # record by the caller (`Server.answer/3`, outside this server); the record's owner runs it
      %{"status" => "open", "request" => rid} ->
        case ans["option"] do
          "approve" ->
            {{:decide, Adhoc.store(st), st.topic, rid, decider_writer(st, ans), :accept}, st}

          "reject" ->
            {{:decide, Adhoc.store(st), st.topic, rid, decider_writer(st, ans), :reject}, st}

          _ ->
            {{:error, :unknown_option}, st}
        end

      %{"status" => "open"} = a ->
        st = %{st | cards: Map.put(st.cards, id, Map.put(a, "status", "answered"))} |> save()
        {:ok, on_answer(st, a, ans)}

      _ ->
        {{:error, :not_open}, st}
    end
  end

  defp decider_writer(_st, %{"by" => "human"}), do: "lili"
  defp decider_writer(st, _ans), do: "manager:" <> to_string(st.root_sid)

  @doc "The decision on request card `id` was written: mark it answered and tell the requester of a rejection."
  def request_answered(st, id, ans) do
    case st.cards[id] do
      %{"status" => "open", "request" => _} = a ->
        st = %{st | cards: Map.put(st.cards, id, Map.put(a, "status", "answered"))} |> save()
        if ans["option"] == "reject", do: on_answer(st, a, ans), else: st

      _ ->
        st
    end
  end

  @doc "The ask store closed card `id` outside `answer/3` (its answer reply timed out): it no longer counts as waiting."
  def closed(st, id) do
    case st.cards[id] do
      %{"status" => "open"} = a -> %{st | cards: Map.put(st.cards, id, Map.put(a, "status", "closed"))} |> save()
      _ -> st
    end
  end

  @doc """
  Open a card. `extra` (a request card: `"request" => id`) is merged into the ask; a request card offers only
  approve and reject, since a standing grant would let the action run outside its request.
  """
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def open_card(st, sid, w, decl, values, summary, why, extra \\ %{}) do
    scope = Grants.grant_scope_of(decl, values)
    allows = Grants.describe_grant(scope)
    id = new_id("a")

    ask = %{
      "id" => id,
      "node" => sid,
      "session" => sid,
      "status" => "open",
      "created_at" => iso(st),
      "kind" => "question",
      "takeaway" => trunc("Run #{summary}?", 120),
      "body" => trunc(card_body(w, decl, values, why), 3800),
      "options" => card_options(allows),
      "blocking" => true,
      "meanwhile" => "nothing else: waiting for this",
      "allow_free_text" => false,
      "irreversible_class" => "action",
      "auto_assume" => false,
      "action_req" => card_request(sid, w, decl, values, summary, why),
      "gate" => %{"allows" => allows, "grantable" => true, "grant_scope" => scope, "classes" => [Decl.grant_class()]}
    }

    ask =
      if extra["request"],
        do: ask |> Map.merge(extra) |> Map.put("options", @action_options) |> put_in(["gate", "grantable"], false),
        else: Map.merge(ask, extra)

    ask = Polianka.Tools.ManagerCards.route(ask, %{topic: Map.get(st, :topic)})
    emit(st, "ask.created", sid, ask, ask["takeaway"])
    st = %{st | cards: Map.put(st.cards, id, ask)} |> save()

    ok(
      st,
      "Action #{summary} is waiting for #{decider(ask)}'s approval (#{id}; only #{decider(ask)} can approve). Continue other work. The outcome arrives as a message.",
      %{ask: id},
      true
    )
  end

  @doc "Who decides this card: the manager when it was routed there, else Lili."
  def decider(%{"route" => "manager"}), do: "your manager"
  def decider(_ask), do: Polianka.Human.agent()

  defp card_request(sid, w, decl, values, summary, why) do
    %{
      "kind" => "run",
      "name" => decl.name,
      "args" => values,
      "summary" => summary,
      "session" => sid,
      "session_name" => w.name,
      "mode" => w.mode,
      "why" => if(why == "", do: nil, else: why),
      "decl_hash" => Decl.decl_hash(decl),
      "approve" => decl.approve,
      "health" => decl.health != nil,
      "rollback" => decl.rollback != nil
    }
  end

  defp card_body(w, decl, values, why) do
    arg_lines = Enum.map(values, fn {k, x} -> "- `#{k}` = `#{x}`" end)

    (["**#{w.name}** (#{w.mode || "?"}) asks to run **#{decl.name}** outside the sandbox."] ++
       if(arg_lines != [], do: ["" | arg_lines], else: []) ++
       if(why != "", do: ["", "Why: #{trunc(why, 300)}"], else: []) ++
       [
         "",
         "Runs: `#{Enum.join(decl.run, " ")}`#{if decl.health, do: " · health `#{Enum.join(decl.health, " ")}`"}#{if decl.rollback, do: " · rolls back on failure"} · timeout #{decl.timeout_s}s"
       ])
    |> Enum.join("\n")
  end

  defp card_options(allows) do
    [hd(@action_options)] ++
      Enum.map(@grant_options, &Map.update!(&1, "consequence", fn c -> "#{c}: #{allows}" end)) ++
      @all_grant_options ++ tl(@action_options)
  end

  defp on_answer(st, ask, ans) do
    req = ask["action_req"]
    opt = to_string(ans["option"] || "")
    sid = req["session"] || ask["session"]
    w = who(st, sid) || %{name: req["session_name"], mode: req["mode"], manager: false}
    by = ans["by"]

    if opt == "reject" do
      note(
        st,
        sid,
        "[polianka action] #{approver(by)} rejected #{req["summary"]}#{if ans["text"], do: ": \"#{ans["text"]}\""}. It did not run. Don't re-request it or work around it; report what is blocked."
      )

      manager_line(
        st,
        sid,
        "[polianka action] #{approver(by)} rejected #{req["summary"]} for #{w.name}."
      )

      st
    else
      approve(st, ask, req, opt, {sid, w, by})
    end
  end

  # the answer approved the run: check the declaration still matches what the card showed
  defp approve(st, ask, req, opt, {sid, w, by}) do
    reqs = [%{"sid" => sid, "name" => w.name, "ask" => ask["id"]}]
    fail = fn why -> Runs.not_run(st, reqs, req["summary"], why, sid) end
    decl = read(st).actions[req["name"]]

    cond do
      decl == nil -> fail.("the declaration is gone or invalid in .pi/hub.json")
      Decl.decl_hash(decl) != req["decl_hash"] -> fail.("its declaration changed after the card was shown")
      not Decl.mode_allowed?(decl, w.mode) -> fail.("it is not available to #{w.mode || "this session"} any more")
      true -> approve_valid(st, {ask, req, opt, sid, w, by}, decl, reqs, fail)
    end
  end

  defp approve_valid(st, {ask, req, opt, sid, w, by}, decl, reqs, fail) do
    case Decl.validate_args(decl, req["args"]) do
      {:error, es} -> fail.(Enum.join(es, "; "))
      {:ok, values} -> approved(st, {ask, req, opt, sid, w, by}, decl, values, reqs)
    end
  end

  defp approved(st, {ask, req, opt, sid, w, by}, decl, values, reqs) do
    {wh, all?} = Grants.grant_opt(opt) || {nil, false}
    grant_id = grant_for(st, decl, values, {opt, wh, all?}, {ask, sid, w})
    ctx = {ask, req, sid, w, approval_how(by, opt, wh)}
    dispatch(st, ctx, decl, values, {opt, wh, all?, grant_id}, reqs)
  end

  # the grant the answer asked for: a session grant (approve_grant) or one for the topic (wh option)
  defp grant_for(st, decl, values, {opt, wh, all?}, {ask, sid, w}) do
    cond do
      opt == "approve_grant" -> Grants.create_grant(st, decl, values, w.mode, ask["id"], nil, nil)
      wh -> Grants.create_grant(st, decl, values, w.mode, ask["id"], wh, sid, all?)
      true -> nil
    end
  end

  defp approval_how("manager", _opt, _wh), do: "manager"

  defp approval_how(_by, opt, wh) do
    if opt == "approve_grant" or wh, do: "#{Polianka.Human.agent()} (+grant)", else: Polianka.Human.agent()
  end

  # run now, join the live run of the same args, queue behind another run, or wait while the runner is held
  defp dispatch(st, ctx, decl, values, grant, reqs) do
    {_ask, _req, sid, _w, _how} = ctx
    live = live_run(st, decl.name)

    cond do
      live && live["args"] == values -> join_live_run(st, live, hd(reqs), sid)
      live -> enqueue_behind(st, ctx, decl, values, live)
      st.held -> enqueue_behind(st, ctx, decl, values, Runs.hold())
      true -> start_approved(st, ctx, decl, values, grant)
    end
  end

  defp join_live_run(st, live, requester, sid) do
    st = put_run(st, add_requester(live, requester)) |> save()

    note(
      st,
      sid,
      "[polianka action] Approved: #{live["summary"]} is already running (for #{live["session_name"]}); you'll get the same outcome message when it ends.",
      false
    )

    st
  end

  defp enqueue_behind(st, {ask, req, sid, w, how}, decl, values, behind) do
    {_, st} = Runs.enqueue(st, sid, w, decl, values, req["summary"], how, ask["id"], behind, req["decl_hash"])
    st
  end

  # who approved: the topic's manager under its delegation, or Lili
  defp approver("manager"), do: "the manager"
  defp approver(_), do: Polianka.Human.cap(Polianka.Human.agent())

  defp start_approved(st, {ask, req, sid, _w, how}, decl, values, {opt, wh, all?, grant_id}) do
    {run, st} = Runs.start(st, sid, decl, values, how, ask["id"], nil)
    extra = Grants.grant_note(opt, wh, all?, grant_id, decl, values)

    note(
      st,
      sid,
      "[polianka action] #{approver(how)} approved #{req["summary"]}#{extra}; it is running now (#{run["id"]}). You'll get one more message when it ends.",
      false
    )

    st
  end
end
