defmodule Polianka.Actions.Server do
  @moduledoc """
  Topic actions runtime, port of `ext/src/runtime/actionsrt.ts` (D71). One per topic root.

  A session requests a declared action of the topic repo's `.pi/hub.json`; the request either
  joins the live run with the same args, joins a queued one, points at its open card, runs at
  once (`approve: auto`, or a standing human grant covers it), queues behind a live run of the
  same action, or opens an action card (an `ask.created` with `action_req` + `gate`). Lili's
  answer comes back through `answer/3`.

  Restart safety (idempotency): the run record is persisted with `state: "running"` before the
  command starts. A node that comes back finds it still running and closes it as aborted with
  "state unknown, check the log": it never runs an action twice. Requests may carry an
  idempotency `key` (the tool call id); a repeated key gets the first reply back.

  `restart_root` (B63/B68, TS actionsrt.ts): after a good run the `restart_root` dep relaunches
  the topic's manager once (its session daemons hot-swap to a new binary on their own when
  idle, so `restart_hosts` stays a log note). While the manager relaunch is pending
  (`hold/2`), an auto/granted request or an approved card is queued behind the restart and
  starts when it is released, never killed by it; held entries survive a node restart.

  Everything outside the runtime is a dep (all optional, see `@default_deps`):
  `emit.(type, node, payload, takeaway)`, `note.(sid, text, wake?)`, `manager_line.(sid, text)`,
  `post.(attrs, session) -> post id | nil`, `who.(sid) -> %{name, mode, manager} | nil`,
  `grants.() -> [grant]`, `create_grant.(attrs) -> id | nil`, `exec`, `sleep`, `now_ms`, `env`,
  `log`.
  """
  use GenServer
  require Logger
  alias Polianka.Actions.{Decl, Runner}

  @vsn 2
  @keep_runs 100
  @answer_options ~w(approve grant_session grant_24h grant_topic grant_all_24h grant_all_7d grant_all_topic approve_grant reject)
  @keep_keys 200
  @grant_days 30
  @day_ms 24 * 3600_000

  @action_options [
    %{"id" => "approve", "label" => "Approve", "consequence" => "runs now, outside the sandbox"},
    %{"id" => "reject", "label" => "Reject", "consequence" => "does not run; the requester is told"}
  ]
  @grant_options [
    %{"id" => "grant_session", "label" => "This session", "consequence" => "always allow this for this session"},
    %{"id" => "grant_24h", "label" => "This topic · 24 h", "consequence" => "always allow this for the whole topic, for 24 hours"},
    %{"id" => "grant_topic", "label" => "This topic · always", "consequence" => "always allow this for the whole topic until you revoke it"}
  ]
  # all-actions grants (scope.actions ["*"]): Lili lets the manager run every action of the topic without a tap
  @all_grant_options [
    %{"id" => "grant_all_24h", "label" => "All actions · 24 h", "consequence" => "let the manager run every action of this topic without asking, for 24 hours"},
    %{"id" => "grant_all_7d", "label" => "All actions · 7 d", "consequence" => "let the manager run every action of this topic without asking, for 7 days"},
    %{"id" => "grant_all_topic", "label" => "All actions · until revoked", "consequence" => "let the manager run every action of this topic without asking until you revoke it"}
  ]
  @any_action "*"
  @ref_args ~w(ref sha)
  # QueuedRec.behind of a run held for the root's restart (TS HOLD_ID)
  @hold_id "root-restart"
  @hold %{"id" => @hold_id, "summary" => "the root restart", "session_name" => "polianka"}

  # ------------------------------------------------------------------ API

  @doc """
  opts: `repo` (root folder; `.pi/hub.json` is read fresh every request), `rt_dir` (actions.json),
  `dev_dir` (logs under `actions/`), `root_sid`, `name`, `deps`.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "hub_action{name,args,why,supersedes}. Replies `{:ok, %{text, details, terminate}}` | `{:error, code, msg}`."
  def request(s, sid, params, key \\ nil), do: GenServer.call(s, {:request, sid, params, key}, call_timeout())

  @doc "hub_action_cancel{id, reason}."
  def cancel(s, sid, params), do: GenServer.call(s, {:cancel, sid, params}, call_timeout())

  @doc "Lili's answer to an action card (`ans`: `%{\"option\", \"text\"}`)."
  def answer(s, ask_id, ans), do: GenServer.call(s, {:answer, ask_id, ans}, call_timeout())

  @doc "Runs, queue and open cards (for UIs and tests)."
  def snapshot(s), do: GenServer.call(s, :snapshot, call_timeout())

  @doc "B68: `true` while the topic's manager relaunch is pending; `false` releases what was held."
  def hold(s, on?), do: GenServer.cast(s, {:hold, on? == true})

  @doc "D71: nil when the tool call leaves the `actions` block of .pi/hub.json alone, else `{:block, reason}` (an edit opens a diff card)."
  def hub_json_gate(s, sid, tool, input, cwd), do: GenServer.call(s, {:hub_json_gate, sid, tool, input, cwd}, call_timeout())

  @doc "Prompt lines for a session mode (the actions this mode may request)."
  def prompt_lines(s, mode), do: GenServer.call(s, {:prompt_lines, mode}, call_timeout())

  # ------------------------------------------------------------------ init / recover


  # tests raise this under full-suite load (config :polianka, :actions_call_timeout)
  defp call_timeout, do: Application.get_env(:polianka, :actions_call_timeout, 2_500)

  @impl true
  def init(opts) do
    repo = Keyword.fetch!(opts, :repo)
    rt_dir = Keyword.get(opts, :rt_dir, Path.join(repo, ".pi/rt"))
    deps = Map.merge(default_deps(), Map.new(Keyword.get(opts, :deps, %{})))

    st = %{
      repo: repo,
      file: Path.join(rt_dir, "actions.json"),
      dev_dir: Keyword.get(opts, :dev_dir, Path.join(repo, ".pi/dev")),
      root_sid: Keyword.get(opts, :root_sid),
      topic: Keyword.get(opts, :topic),
      deps: deps,
      runs: [],
      queued: [],
      cards: %{},
      grant_uses: %{},
      keys: [],
      live: %{},
      tasks: %{},
      held: false,
      hold_release_ms: Keyword.get(opts, :hold_release_ms, 3_000),
      handoff_poll_ms: Keyword.get(opts, :handoff_poll_ms, 2_000),
      handoff_wait_ms: Keyword.get(opts, :handoff_wait_ms, 600_000)
    }

    # the runner process is linked: a crashed runtime never leaves a run going that it can no longer report
    Process.flag(:trap_exit, true)
    {:ok, st |> load() |> recover()}
  end

  @impl true
  def code_change(_old, st, _extra) do
    base = %{runs: [], queued: [], cards: %{}, grant_uses: %{}, keys: [], live: %{}, tasks: %{}, root_sid: nil, topic: nil, held: false, hold_release_ms: 3_000, handoff_poll_ms: 2_000, handoff_wait_ms: 600_000}
    st = Map.merge(base, st)
    {:ok, %{st | deps: Polianka.Actions.Defaults.refresh(st[:deps], __MODULE__)}}
  end

  defp load(st) do
    case File.read(st.file) do
      {:ok, txt} ->
        case JSON.decode(txt) do
          {:ok, j} when is_map(j) ->
            %{st | runs: j["runs"] || [], queued: j["queued"] || [], cards: j["cards"] || %{}, grant_uses: j["grant_uses"] || %{}, keys: j["keys"] || []}

          _ ->
            st
        end

      _ ->
        st
    end
  end

  defp save(st) do
    File.mkdir_p!(Path.dirname(st.file))
    body = %{"runs" => Enum.take(st.runs, -@keep_runs), "queued" => st.queued, "cards" => st.cards, "grant_uses" => st.grant_uses, "keys" => Enum.take(st.keys, -@keep_keys)}
    :ok = Polianka.EventStore.Fsync.write_atomic(st.file, JSON.encode!(body))
    st
  end

  # a run that was in flight when the previous node died is closed as aborted and reported: never re-run
  defp recover(st) do
    open = Enum.filter(st.runs, &(&1["state"] == "running"))

    # A run that handed its outcome over before the root stopped (a hot reload falling back to a restart writes
    # {"state":"restarting"} to POLIANKA_ACTION_RESULT, and a detached finisher writes the verdict) is followed
    # to its end instead of being reported as aborted.
    {handoff, open} = Enum.split_with(open, &(read_result(&1) != nil))

    st =
      Enum.reduce(handoff, st, fn r, st ->
        Process.send_after(self(), {:poll_result, r["id"], System.monotonic_time(:millisecond) + st.handoff_wait_ms}, st.handoff_poll_ms)
        %{st | live: Map.put(st.live, r["name"], r["id"])}
      end)

    st =
      Enum.reduce(open, st, fn r, st -> abort_run(st, r, "#{r["summary"]} ✗ aborted (the root restarted mid-run; state unknown)") end)

    # B68: held for a root restart: they survive it and start after it; the rest is dropped
    {keep, dropped} = Enum.split_with(st.queued, &(&1["behind"] == @hold_id))

    for q <- dropped, r <- q["requesters"] || [] do
      note(st, r["sid"], "[polianka action] #{q["summary"]} was approved and queued, but the root restarted before it could start (the run ahead of it is in an unknown state). It did NOT run; check the state, then request it again.")
    end

    st = %{st | queued: keep}
    if keep != [], do: Process.send_after(self(), :release_held, st.hold_release_ms)
    if open != [] or dropped != [], do: save(st), else: st
  end

  defp abort_run(st, r, line) do
    r = Map.merge(r, %{"state" => "aborted", "ended_at" => iso(st), "outcome" => "aborted", "line" => line})
    append_log(r["log"], "# #{line}")
    if r["intent"], do: emit(st, "intent.completed", r["session"], intent_end(r["intent"], "failed"), line)
    att = if File.exists?(r["log"] || ""), do: [%{"path" => r["log"], "caption" => "log #{r["id"]}"}], else: []
    call(st, :post, [%{"takeaway" => trunc(line, 200), "level" => "milestone", "attachments" => att}, r["session"]])

    for q <- requesters(r),
        do: note(st, q["sid"], "[polianka action] #{line}. Check the state by hand (log: #{rel(st, r["log"])}) before re-running.")

    put_run(st, r)
  end

  # ------------------------------------------------------------------ calls

  @impl true
  def handle_call({:request, sid, p, key}, from, st) do
    # the internal "landed check passed" marker can never come from tool input
    p = if is_map(p), do: Map.delete(p, "__landed_ok"), else: p

    case key && Enum.find(st.keys, &match?([^key, _], &1)) do
      [_, "pending"] ->
        {:reply, {:error, "unknown", "this request (same idempotency key) was in flight when the root restarted: its outcome is unknown, check the log (hub_action runs) before requesting again"}, st}

      [_, reply] ->
        {:reply, decode_reply(reply), st}

      _ ->
        st = if key, do: %{st | keys: (st.keys ++ [[key, "pending"]]) |> Enum.take(-@keep_keys)}, else: st
        run_request(st, from, sid, p, key)
    end
  end

  def handle_call({:cancel, sid, p}, _from, st) do
    {reply, st} =
      safe(st, fn ->
        a = withdrawable!(st, sid, to_string(p["id"] || ""))
        why = String.trim(to_string(p["reason"] || ""))
        if why == "", do: fail!("invalid_args", "reason is required (one line; Lili sees it on the card and the requester is told)")
        st = withdraw(st, a["id"], why, if(who(st, sid).manager, do: "manager", else: who(st, sid).name))
        {{:ok, %{text: "Withdrew #{a["action_req"]["summary"]} (#{a["id"]}): it did not run and its card is gone from Lili's list.", details: %{ask: a["id"], status: "cancelled"}, terminate: false}}, st}
      end)

    {:reply, reply, st}
  end

  def handle_call({:answer, id, ans}, _from, st) do
    case st.cards[id] do
      %{"status" => "open"} when not is_map_key(ans, "by") or :erlang.map_get("by", ans) != "human" ->
        {:reply, {:error, :not_human}, st}

      %{"status" => "open"} when not is_map_key(ans, "option") or :erlang.map_get("option", ans) not in @answer_options ->
        {:reply, {:error, :unknown_option}, st}

      %{"status" => "open"} = a ->
        st = %{st | cards: Map.put(st.cards, id, Map.put(a, "status", "answered"))} |> save()
        {:reply, :ok, on_answer(st, a, ans)}

      _ ->
        {:reply, {:error, :not_open}, st}
    end
  end

  def handle_call({:hub_json_gate, sid, tool, input, cwd}, _from, st) do
    case Polianka.Actions.HubJson.classify(st.repo, tool, input, cwd) do
      nil -> {:reply, nil, st}
      {:shell} -> {:reply, {:block, Polianka.Actions.HubJson.shell_reason()}, st}
      {:propose, cur, proposed, ob, nb} -> propose_edit(st, sid, cur, proposed, ob, nb)
    end
  rescue
    e -> {:reply, {:block, "[polianka action] Not applied: the hub.json check failed (#{Exception.message(e)})."}, st}
  end

  def handle_call(:snapshot, _from, st),
    do: {:reply, %{runs: st.runs, queued: st.queued, cards: st.cards, live: st.live, grant_uses: st.grant_uses}, st}

  def handle_call({:prompt_lines, mode}, _from, st), do: {:reply, Decl.prompt_lines(read(st).actions, mode), st}

  defp safe(st, f) do
    try do
      f.()
    catch
      {:cmd_fail, code, msg} -> {{:error, code, msg}, st}
    end
  end

  defp fail!(code, msg), do: throw({:cmd_fail, code, msg})

  defp encode_reply({:ok, m}), do: %{"ok" => true, "text" => m.text, "details" => JSON.decode!(JSON.encode!(m.details)), "terminate" => m[:terminate] || false}
  defp encode_reply({:error, c, m}), do: %{"ok" => false, "code" => c, "msg" => m}
  defp decode_reply(%{"ok" => true} = r), do: {:ok, %{text: r["text"], details: r["details"], terminate: r["terminate"]}}
  defp decode_reply(%{"ok" => false} = r), do: {:error, r["code"], r["msg"]}
  defp decode_reply(r), do: r

  # ------------------------------------------------------------------ request

  # runs the request; a deploy ref first goes through the landed check in a separate process
  # (its git calls must not block this server), and the reply then comes from handle_info
  defp run_request(st, from, sid, p, key) do
    case (try do
            {:done, safe(st, fn -> do_request(st, sid, p) end)}
          catch
            {:needs_landed, ref} -> {:check, ref}
          end) do
      {:done, {reply, st}} ->
        {reply, st} = settle_key(st, key, reply)
        {:reply, reply, st}

      {:check, ref} ->
        me = self()
        repos = (st.deps.known_repos && call(st, :known_repos, [])) || [st.repo]
        git = st.deps.git

        Polianka.Bg.start("landed check #{ref}", fn ->
          t = Task.async(Polianka.Actions.Server, :landed_check, [git, repos, ref])
          res = case Task.yield(t, 2_000) || Task.shutdown(t, :brutal_kill) do
            {:ok, r} -> r
            _ -> :timeout
          end
          send(me, {:landed, from, sid, p, key, res})
        end)

        {:noreply, st}
    end
  end

  defp settle_key(st, nil, reply), do: {decode_reply(encode_reply(reply)), st}

  defp settle_key(st, key, reply),
    do: {decode_reply(encode_reply(reply)), save(%{st | keys: Enum.map(st.keys, fn [^key, _] -> [key, encode_reply(reply)]; k -> k end)})}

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
        do: Enum.reduce(stale_cards(st, sid, fresh), st, fn old, st -> if old["id"] == explicit, do: st, else: withdraw(st, old["id"], "superseded by newer request #{fresh} ", nil) end),
        else: st

    {reply, st}
  end

  defp request_inner(st, sid, p) do
    w = who(st, sid) || fail!("no_such_node", sid)
    rd = read(st)
    name = String.trim(to_string(p["name"] || ""))
    visible = rd.actions |> Map.values() |> Enum.filter(&Decl.mode_allowed?(&1, w.mode)) |> Enum.map(& &1.name) |> Enum.sort()

    if name == "" do
      {{:ok, %{text: if(visible != [], do: "Available actions: #{Enum.join(visible, ", ")}.", else: "This topic declares no actions you can request."), details: %{actions: visible}, terminate: false}}, st}
    else
      if rd.error, do: fail!("invalid_args", "actions: #{rd.error}")

      decl =
        rd.actions[name] ||
          if(rd.invalid[name],
            do: fail!("invalid_args", "action #{name} is invalid in .pi/hub.json and cannot run: #{rd.invalid[name]}"),
            else: fail!("invalid_args", "no action #{name}. #{if visible != [], do: "Available: #{Enum.join(visible, ", ")}.", else: "This topic declares none."} To add one, ask Lili (a build session can propose it; she approves the edit)."))

      unless Decl.mode_allowed?(decl, w.mode),
        do: fail!("refused", "action #{name} is not available to #{w.mode || "reviewer"} sessions (modes: #{Enum.join(decl.modes, ", ")}). Ask a session of an allowed mode.")

      values =
        case Decl.validate_args(decl, p["args"]) do
          {:ok, v} -> v
          {:error, es} -> fail!("invalid_args", Enum.join(es, "; "))
        end

      if decl.name == "deploy" and values["ref"] not in [nil, ""] and p["__landed_ok"] != true,
        do: throw({:needs_landed, values["ref"]})

      summary = Decl.summary_of(decl, values)
      live = live_run(st, name)
      me = %{"sid" => sid, "name" => w.name, "ask" => nil}
      dup_q = Enum.find(st.queued, &(&1["name"] == name and &1["args"] == values))
      dup = Enum.find(open_cards(st, sid), &(&1["action_req"]["name"] == name and &1["action_req"]["args"] == values))
      why = String.trim(to_string(p["why"] || ""))
      granted = if decl.approve == "auto", do: nil, else: find_grant(st, name, values, w.mode, sid)

      cond do
        live && live["args"] == values ->
          st = put_run(st, add_requester(live, me)) |> save()
          ago = div(now(st) - ms_of(live["started_at"]), 1000)
          ok(st, "#{live["summary"]} is already running (started #{ago}s ago for #{live["session_name"]}). You'll get the same outcome message when it ends; continue other work or end your turn.", %{run: live["id"], joined: true})

        dup_q ->
          st = %{st | queued: Enum.map(st.queued, &if(&1["id"] == dup_q["id"], do: add_requester(&1, me), else: &1))} |> save()
          ok(st, "#{dup_q["summary"]} is already approved and queued behind #{(live && live["summary"]) || "the running " <> name}; it starts when that ends. You'll get a message at its start and its end.", %{queued: dup_q["id"], joined: true}, true)

        dup ->
          ok(st, "Action #{summary} is already waiting for Lili (#{dup["id"]}). End your turn; the outcome arrives as a message.", %{ask: dup["id"], duplicate: true}, true)

        live && (decl.approve != "ask" || granted) ->
          if decl.approve != "auto" and !granted do
            open_card(st, sid, w, decl, values, summary, why)
          else
            {how, st} = if decl.approve == "auto", do: {"auto", st}, else: {"grant #{granted}", use_grant(st, granted, sid, summary)}
            {q, st} = enqueue(st, sid, w, decl, values, summary, how, nil, live, nil)
            ok(st, "#{summary} is queued: #{live["summary"]} is running; it starts when that ends and you'll get a message at its start and its end. Continue other work or end your turn.", %{queued: q["id"]})
          end

        st.held and (decl.approve == "auto" or granted) ->
          {how, st} = if decl.approve == "auto", do: {"auto", st}, else: {"grant #{granted}", use_grant(st, granted, sid, summary)}
          {q, st} = enqueue(st, sid, w, decl, values, summary, how, nil, @hold, nil)
          ok(st, "#{summary} is queued: the root is restarting; it starts right after and you'll get a message at its start and its end. End your turn.", %{queued: q["id"]})

        decl.approve == "auto" ->
          {run, st} = start(st, sid, decl, values, "auto", nil, nil)
          ok(st, "Running #{summary} now (no approval needed). You'll get one message with the outcome (#{run["id"]}); continue other work or end your turn.", %{run: run["id"]})

        granted ->
          st = use_grant(st, granted, sid, summary)
          {run, st} = start(st, sid, decl, values, "grant #{granted}", nil, nil)
          ok(st, "Running #{summary} (standing grant #{granted}). You'll get one message with the outcome; continue other work or end your turn.", %{run: run["id"], grant: granted})

        true ->
          open_card(st, sid, w, decl, values, summary, why)
      end
    end
  end

  defp ok(st, text, details, terminate \\ false), do: {{:ok, %{text: text, details: details, terminate: terminate}}, st}

  defp add_requester(rec, me) do
    rs = rec["requesters"] || [%{"sid" => rec["session"], "name" => rec["session_name"], "ask" => rec["ask"]}]
    rs = if Enum.any?(rs, &(&1["sid"] == me["sid"])), do: rs, else: rs ++ [me]
    Map.put(rec, "requesters", rs)
  end

  defp withdrawable!(st, sid, id) do
    a = st.cards[id] || fail!("invalid_args", "unknown ask #{id}")
    if not (who(st, sid) || %{manager: false}).manager and a["session"] != sid, do: fail!("refused", "not your action request")

    if a["status"] != "open",
      do: fail!("already_answered", "#{id} is already #{if a["status"] == "cancelled", do: "withdrawn", else: a["status"]}: nothing to withdraw")

    a
  end

  defp withdraw(st, id, why, by) do
    case st.cards[id] do
      %{"status" => "open"} = a ->
        reason = "#{if by in ["manager", nil], do: "withdrawn by manager", else: "withdrawn by #{by}"}: #{trunc(why, 200)}"
        emit(st, "ask.cancelled", a["session"], %{"ask" => id, "reason" => reason}, nil)
        st = %{st | cards: Map.put(st.cards, id, Map.put(a, "status", "cancelled"))} |> save()
        req = a["action_req"]
        rsid = req["session"] || a["session"]

        if rsid && rsid != st.root_sid,
          do: note(st, rsid, "[polianka action] The manager withdrew #{req["summary"]}: #{trunc(why, 200)}. It did not run#{if String.starts_with?(why, "superseded"), do: "; a newer request replaces it"}. Don't re-request it unless that changes.", false)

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

  defp open_cards(st, sid), do: st.cards |> Map.values() |> Enum.filter(&(&1["status"] == "open" and &1["session"] == sid))

  # ------------------------------------------------------------------ grants

  # grants dep: arity 1 gets the topic (so one topic's grants never cover another's), arity 0 the legacy list
  defp grants(st) do
    case st.deps[:grants] do
      f when is_function(f, 1) -> call(st, :grants, [st[:topic]])
      _ -> call(st, :grants, [])
    end
  end

  defp find_grant(st, name, values, mode, sid) do
    Enum.find_value(grants(st) || [], fn g ->
      f = g["fields"] || %{}
      used = st.grant_uses[g["id"]] || 0
      f = if f["max_uses"] != nil, do: Map.put(f, "uses_left", to_num(f["max_uses"]) - used), else: f
      if Decl.grant_covers?(Map.put(g, "fields", f), name, values, mode, sid, now(st)), do: g["id"]
    end)
  end

  defp use_grant(st, id, sid, summary) do
    uses = (st.grant_uses[id] || 0) + 1
    st = %{st | grant_uses: Map.put(st.grant_uses, id, uses)} |> save()
    cls = Decl.grant_class()
    f = Enum.find_value(grants(st) || [], %{}, fn g -> if g["id"] == id, do: g["fields"] || %{} end)
    any? = @any_action in (get_in(f, ["scope", "actions"]) || [])
    name = case who(st, sid) do %{name: n} -> n; _ -> sid end
    # a wildcard grant is "run actions without a tap": the audit line says so (its Undo revokes the grant)
    why =
      if any?,
        do: "#{name} ran #{summary} unsupervised under the all-actions grant #{id}#{if f["expires_at"], do: " (until #{f["expires_at"]})"}",
        else: "#{name} ran #{summary} under grant #{id}"

    emit(st, "grant.changed", sid, %{"op" => "used", "grant" => id, "policy" => id, "class" => cls, "d12_class" => cls, "uses" => uses, "node" => sid, "cmd_excerpt" => summary, "why" => why, "unsupervised" => any?},
      String.slice(if(any?, do: "#{name} ran #{summary} unsupervised (grant #{id})", else: "grant #{id} used: #{summary}"), 0, 120))

    st
  end

  defp grant_scope_of(decl, values) do
    enums = for {n, s} <- decl.args, is_list(s["enum"]), Map.has_key?(values, n), into: %{}, do: {n, [values[n]]}
    if enums == %{}, do: %{"actions" => [decl.name]}, else: %{"actions" => [decl.name], "args" => enums}
  end

  @doc "grants.ts describeGrant for topic_action."
  def describe_grant(scope) do
    args = (scope["args"] || %{}) |> Enum.sort() |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{Enum.join(v, "|")}" end)
    acts = Enum.join(scope["actions"] || [], ", ")

    if @any_action in (scope["actions"] || []),
      do: "run any action without asking",
      else: "run #{if acts == "", do: "an action", else: acts}#{if args != "", do: " (#{args})"}"
  end

  # duration and breadth of an "always allow" option: {when, all_actions?}
  defp grant_opt("grant_session"), do: {"session", false}
  defp grant_opt("grant_24h"), do: {"24h", false}
  defp grant_opt("grant_topic"), do: {"topic", false}
  defp grant_opt("grant_all_24h"), do: {"24h", true}
  defp grant_opt("grant_all_7d"), do: {"7d", true}
  defp grant_opt("grant_all_topic"), do: {"topic", true}
  defp grant_opt(_), do: nil

  defp when_text("session"), do: "this session"
  defp when_text("24h"), do: "this topic, 24 h"
  defp when_text("7d"), do: "this topic, 7 d"
  defp when_text(_), do: "this topic, always"

  defp when_expiry("24h", st), do: iso_ms(now(st) + @day_ms)
  defp when_expiry("7d", st), do: iso_ms(now(st) + 7 * @day_ms)
  defp when_expiry(_, _), do: nil

  defp create_grant(st, decl, values, mode, ask_id, wh, sid, all? \\ false) do
    attrs =
      if wh == nil do
        scope = %{"actions" => [decl.name]} |> then(&if(mode, do: Map.put(&1, "modes", [mode]), else: &1))
        scope = if values == %{}, do: scope, else: Map.put(scope, "args", Map.new(values, fn {k, x} -> {k, [x]} end))

        %{"cls" => Decl.grant_class(), "scope" => scope, "when" => nil, "expires_at" => iso_ms(now(st) + @grant_days * @day_ms),
          "note" => trunc("action grant: #{decl.name} #{JSON.encode!(values)} (#{mode || "any"}, #{@grant_days} days)", 300), "ask" => ask_id, "via" => "card"}
      else
        scope = if all?, do: %{"actions" => [@any_action]}, else: grant_scope_of(decl, values)

        %{"cls" => Decl.grant_class(), "scope" => scope, "when" => wh, "session" => sid, "ask" => ask_id, "via" => "card", "allows" => describe_grant(scope),
          "expires_at" => when_expiry(wh, st)}
      end

    attrs = if st[:topic], do: Map.put(attrs, "topic", st[:topic]), else: attrs

    try do
      call(st, :create_grant, [attrs])
    rescue
      e -> call(st, :log, ["action grant: #{Exception.message(e)}"]); nil
    end
  end

  # ------------------------------------------------------------------ cards

  defp open_card(st, sid, w, decl, values, summary, why) do
    scope = grant_scope_of(decl, values)
    allows = describe_grant(scope)
    arg_lines = Enum.map(values, fn {k, x} -> "- `#{k}` = `#{x}`" end)

    req = %{"kind" => "run", "name" => decl.name, "args" => values, "summary" => summary, "session" => sid, "session_name" => w.name, "mode" => w.mode,
            "why" => if(why == "", do: nil, else: why), "decl_hash" => Decl.decl_hash(decl), "approve" => decl.approve, "health" => decl.health != nil, "rollback" => decl.rollback != nil}

    body =
      (["**#{w.name}** (#{w.mode || "?"}) asks to run **#{decl.name}** outside the sandbox."] ++
         if(arg_lines != [], do: ["" | arg_lines], else: []) ++
         if(why != "", do: ["", "Why: #{trunc(why, 300)}"], else: []) ++
         ["", "Runs: `#{Enum.join(decl.run, " ")}`#{if decl.health, do: " · health `#{Enum.join(decl.health, " ")}`"}#{if decl.rollback, do: " · rolls back on failure"} · timeout #{decl.timeout_s}s"])
      |> Enum.join("\n")

    options =
      [hd(@action_options)] ++
        Enum.map(@grant_options, &Map.update!(&1, "consequence", fn c -> "#{c}: #{allows}" end)) ++ @all_grant_options ++ tl(@action_options)
    id = new_id("a")

    ask = %{
      "id" => id, "node" => sid, "session" => sid, "status" => "open", "created_at" => iso(st),
      "kind" => "question", "takeaway" => trunc("Run #{summary}?", 120), "body" => trunc(body, 3800), "options" => options,
      "blocking" => true, "meanwhile" => "nothing else: waiting for this", "allow_free_text" => false,
      "irreversible_class" => "action", "auto_assume" => false, "action_req" => req,
      "gate" => %{"allows" => allows, "grantable" => true, "grant_scope" => scope, "classes" => [Decl.grant_class()]}
    }

    emit(st, "ask.created", sid, ask, ask["takeaway"])
    st = %{st | cards: Map.put(st.cards, id, ask)} |> save()
    ok(st, "Action #{summary} is waiting for Lili's approval (#{id}; only she can approve). End your turn now; you'll get one message with the outcome.", %{ask: id}, true)
  end

  defp propose_edit(st, sid, cur, proposed, ob, nb) do
    alias Polianka.Actions.HubJson
    if byte_size(proposed) > HubJson.max_edit_bytes() do
      {:reply, {:block, "[polianka action] Not applied: the proposed hub.json is too large for an approval card."}, st}
    else
      w = who(st, sid) || %{name: sid, mode: nil, manager: false}
      {summary, text} = HubJson.diff(ob, nb)
      parsed = Decl.parse_actions(nb)
      warn = Enum.map(parsed.invalid, fn {k, m} -> "⚠ #{k} is invalid and won't run: #{m}" end) ++ if(parsed.error, do: ["⚠ #{parsed.error}"], else: [])
      file = HubJson.file(st.repo)
      req = %{"kind" => "edit", "session" => sid, "session_name" => w.name, "file" => file, "current_sha" => HubJson.sha16(cur),
              "proposed_sha" => HubJson.sha16(proposed), "proposed" => proposed,
              "summary" => "edit actions: #{if summary == [], do: "(formatting)", else: Enum.join(summary, " ")}"}
      body = (["**#{w.name}** wants to change the `actions` block of `.pi/hub.json` (commands that run outside the sandbox).", "", "```diff", trunc(text, 2800), "```"] ++
                if(warn != [], do: ["" | warn], else: [])) |> Enum.join("\n")
      id = new_id("a")
      ask = %{"id" => id, "node" => sid, "session" => sid, "status" => "open", "created_at" => iso(st), "kind" => "question",
              "takeaway" => trunc("Apply #{req["summary"]}?", 120), "body" => trunc(body, 3800), "options" => HubJson.edit_options(),
              "blocking" => true, "meanwhile" => "nothing else: waiting for this", "allow_free_text" => false,
              "irreversible_class" => "action", "auto_assume" => false, "action_req" => req}
      emit(st, "ask.created", sid, ask, ask["takeaway"])
      st = %{st | cards: Map.put(st.cards, id, ask)} |> save()
      {:reply, {:block, "[polianka action] Not applied: the `actions` block of .pi/hub.json needs Lili's approval. A diff card (#{id}) is with her; end your turn, the result arrives as a message."}, st}
    end
  end

  defp on_answer(st, %{"action_req" => %{"kind" => "edit"} = req} = ask, ans) do
    sid = req["session"] || ask["session"]
    if to_string(ans["option"]) != "approve" do
      note(st, sid, "[polianka action] Lili rejected your change to the actions block of .pi/hub.json; nothing was written. Don't retry it.")
    else
      case Polianka.Actions.HubJson.apply(st.repo, req) do
        :ok ->
          call(st, :log, ["actions block of #{req["file"]} written (ask #{ask["id"]})"])
          note(st, sid, "[polianka action] Lili approved your change to .pi/hub.json; the root wrote it (#{req["summary"]}). It applies to new requests at once and to prompts when sessions restart.")
        {:error, :other_file} -> note(st, sid, "[polianka action] The edit card was for another file; nothing written.")
        {:error, :changed} -> note(st, sid, "[polianka action] Approved, but .pi/hub.json changed since the card was made, so nothing was written. Make the edit again against the current file.")
        {:error, e} -> note(st, sid, "[polianka action] Approved, but writing .pi/hub.json failed: #{inspect(e)}")
      end
    end
    st
  end

  defp on_answer(st, ask, ans) do
    req = ask["action_req"]
    opt = to_string(ans["option"] || "")
    sid = req["session"] || ask["session"]
    w = who(st, sid) || %{name: req["session_name"], mode: req["mode"], manager: false}

    if opt == "reject" do
      note(st, sid, "[polianka action] Lili rejected #{req["summary"]}#{if ans["text"], do: ": \"#{ans["text"]}\""}. It did not run. Don't re-request it or work around it; report what is blocked.")
      manager_line(st, sid, "[polianka action] Lili rejected #{req["summary"]} for #{w.name}.")
      st
    else
      reqs = [%{"sid" => sid, "name" => w.name, "ask" => ask["id"]}]
      fail = fn why -> not_run(st, reqs, req["summary"], why, sid) end
      decl = read(st).actions[req["name"]]

      cond do
        decl == nil -> fail.("the declaration is gone or invalid in .pi/hub.json")
        Decl.decl_hash(decl) != req["decl_hash"] -> fail.("its declaration changed after the card was shown")
        not Decl.mode_allowed?(decl, w.mode) -> fail.("it is not available to #{w.mode || "this session"} any more")
        true ->
          case Decl.validate_args(decl, req["args"]) do
            {:error, es} -> fail.(Enum.join(es, "; "))
            {:ok, values} -> approved(st, ask, req, opt, sid, w, decl, values, reqs)
          end
      end
    end
  end

  defp approved(st, ask, req, opt, sid, w, decl, values, reqs) do
    {wh, all?} = grant_opt(opt) || {nil, false}
    grant_id =
      cond do
        opt == "approve_grant" -> create_grant(st, decl, values, w.mode, ask["id"], nil, nil)
        wh -> create_grant(st, decl, values, w.mode, ask["id"], wh, sid, all?)
        true -> nil
      end

    how = if opt == "approve_grant" or wh, do: "Lili (+grant)", else: "Lili"
    live = live_run(st, decl.name)

    cond do
      live && live["args"] == values ->
        st = put_run(st, add_requester(live, hd(reqs))) |> save()
        note(st, sid, "[polianka action] Approved: #{live["summary"]} is already running (for #{live["session_name"]}); you'll get the same outcome message when it ends.", false)
        st

      live ->
        {_, st} = enqueue(st, sid, w, decl, values, req["summary"], how, ask["id"], live, req["decl_hash"])
        st

      st.held ->
        {_, st} = enqueue(st, sid, w, decl, values, req["summary"], how, ask["id"], @hold, req["decl_hash"])
        st

      true ->
        {run, st} = start(st, sid, decl, values, how, ask["id"], nil)

        extra =
          cond do
            opt == "approve_grant" -> " and created a 30-day grant for it"
            wh -> " and created a standing grant#{if grant_id, do: " #{grant_id}"} (#{when_text(wh)}): #{describe_grant(if all?, do: %{"actions" => [@any_action]}, else: grant_scope_of(decl, values))}"
            true -> ""
          end

        note(st, sid, "[polianka action] Lili approved #{req["summary"]}#{extra}; it is running now (#{run["id"]}). You'll get one more message when it ends.", false)
        st
    end
  end

  defp not_run(st, reqs, summary, why, session) do
    text = "[polianka action] Approved, but #{summary} was NOT run: #{why}. Request it again if it is still needed."
    names = Enum.map_join(reqs, ", ", & &1["name"])
    post = call(st, :post, [%{"takeaway" => trunc("#{summary} ✗ approved but not run: #{why}", 200), "level" => "milestone", "text" => "requested by #{names}"}, session])
    for r <- reqs, do: note(st, r["sid"], if(post, do: "#{text} (post #{post})", else: text))
    manager_line(st, session, "[polianka action] #{summary} for #{names} was approved but not run: #{why}.")
    st
  end

  # ------------------------------------------------------------------ queue

  defp enqueue(st, sid, w, decl, values, summary, how, ask, behind, hash) do
    q = %{"id" => new_id("actq"), "name" => decl.name, "args" => values, "summary" => summary, "session" => sid, "session_name" => w.name, "mode" => w.mode,
          "how" => how, "ask" => ask, "decl_hash" => hash || Decl.decl_hash(decl), "queued_at" => iso(st), "behind" => behind["id"],
          "requesters" => [%{"sid" => sid, "name" => w.name, "ask" => ask}]}

    st = %{st | queued: st.queued ++ [q]} |> save()
    held? = behind["id"] == @hold_id
    note(st, sid, "[polianka action] #{if ask, do: "Lili approved", else: "Accepted"} #{summary}, but #{if held?, do: "the root is restarting right now. It is queued and starts right after the restart", else: "#{behind["summary"]} is still running (for #{behind["session_name"]}). It is queued and starts when that ends"}; the approval stays valid. You'll get a message at its start and its end.", false)
    unless held?, do: manager_line(st, sid, "[polianka action] #{summary} for #{w.name} is queued behind #{behind["summary"]}.")
    {q, st}
  end

  defp drain(st, name) do
    case if(live_run(st, name), do: nil, else: Enum.find(st.queued, &(&1["name"] == name and not (st.held and &1["behind"] == @hold_id)))) do
      nil ->
        st

      q ->
        st = %{st | queued: List.delete(st.queued, q)} |> save()
        fail = fn why -> not_run(st, q["requesters"], q["summary"], why, q["session"]) end
        decl = read(st).actions[q["name"]]
        w = who(st, q["session"])

        cond do
          decl == nil -> fail.("the declaration is gone or invalid in .pi/hub.json")
          Decl.decl_hash(decl) != q["decl_hash"] -> fail.("its declaration changed after it was approved")
          w == nil and q["session"] != st.root_sid -> fail.("its requester is gone")
          not Decl.mode_allowed?(decl, (w || %{mode: q["mode"]}).mode) -> fail.("it is not available to #{(w && w.mode) || "this session"} any more")
          true ->
            case Decl.validate_args(decl, q["args"]) do
              {:error, es} -> fail.(Enum.join(es, "; "))
              {:ok, values} ->
                {run, st} = start(st, q["session"], decl, values, "#{q["how"]}, queued", q["ask"], q["requesters"])
                rs = run["requesters"]
                who_all = Enum.map_join(rs, ", ", & &1["name"])
                for r <- rs, do: note(st, r["sid"], "[polianka action] #{run["summary"]} started (#{run["id"]}#{if length(rs) > 1, do: "; requested by #{who_all}"}). You'll get one message when it ends.", false)
                st
            end
        end
    end
  end

  # ------------------------------------------------------------------ run

  defp start(st, sid, decl, values, how, ask, reqs) do
    w = who(st, sid) || %{name: sid, mode: nil}
    id = new_id("act")
    log = Path.join([st.dev_dir, "actions", "#{id}.log"])

    run = %{"id" => id, "name" => decl.name, "args" => values, "summary" => Decl.summary_of(decl, values), "session" => sid, "session_name" => w.name,
            "mode" => w.mode, "ask" => ask, "how" => how, "state" => "running", "started_at" => iso(st), "ended_at" => nil, "outcome" => nil,
            "line" => nil, "log" => log, "intent" => nil, "post" => nil, "requesters" => reqs || [%{"sid" => sid, "name" => w.name, "ask" => ask}]}

    # intent first, then the persisted "running" record: a restart from here on reports instead of re-running
    cmd = Enum.join(Decl.build_argv(decl.run, values), " ")
    intent = "int_" <> id

    details = %{"summary" => "action #{run["summary"]}", "cmd" => cmd, "expected_effect" => decl.description || "action #{decl.name}", "outputs" => [log],
                "action" => decl.name, "args" => values, "ask" => ask, "cmd_hash" => cmd_hash(cmd)}

    emit(st, "intent.recorded", sid, %{"id" => intent, "node" => sid, "ts" => iso(st), "action" => "custom", "auto" => false, "details" => details}, "action #{run["summary"]}")
    run = Map.put(run, "intent", intent)
    st = %{st | runs: st.runs ++ [run], live: Map.put(st.live, decl.name, id)} |> save()

    header = "# #{run["summary"]} · requested by #{run["session_name"]} (#{run["mode"]}) · approved: #{how} · #{run["started_at"]}"
    me = self()
    d = st.deps
    cwd = Path.expand(decl.cwd, st.repo)

    pid = spawn_link(Polianka.Actions.Job, :run, [me, id, decl, values, %{log: log, header: header, cwd: cwd, env: d.env.() ++ [{"POLIANKA_ACTION_RESULT", result_path(log)}], exec: d.exec, sleep: d.sleep, now: d.now_ms}])

    mref = Process.monitor(pid)

    {run, %{st | tasks: Map.put(st.tasks, mref, {id, pid, decl})}}
  end

  @impl true
  def handle_info({:run_done, id, res}, st) do
    {mref, {_, _, decl}} = Enum.find(st.tasks, fn {_, {i, _, _}} -> i == id end)
    Process.demonitor(mref, [:flush])
    {:noreply, finish(%{st | tasks: Map.delete(st.tasks, mref)}, id, decl, res)}
  end

  def handle_info({:DOWN, mref, :process, _, reason}, st) do
    case st.tasks[mref] do
      {id, _, decl} ->
        r = run_by_id(st, id)
        append_log(r["log"], "runner process died: #{inspect(reason)}")
        st = %{st | tasks: Map.delete(st.tasks, mref)}
        st = abort_run(st, r, "#{r["summary"]} ✗ aborted (the runner died mid-run; state unknown)")
        {:noreply, drain(%{st | live: Map.delete(st.live, decl.name)} |> save(), decl.name)}

      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:landed, from, sid, p, key, res}, st) do
    {reply, st} =
      case res do
        :ok ->
          safe(st, fn -> do_request(st, sid, Map.put(p, "__landed_ok", true)) end)

        {:refused, msg} ->
          {{:error, "refused", msg}, st}

        _ ->
          {{:error, "refused", "deploy refused: could not check in time that #{p["args"]["ref"]} is landed on main (git was slow). Nothing ran; request it again."}, st}
      end

    {reply, st} = settle_key(st, key, reply)
    GenServer.reply(from, reply)
    {:noreply, st}
  end

  def handle_info(:release_held, st), do: {:noreply, release_held(st)}

  def handle_info({:poll_result, id, deadline}, st) do
    r = run_by_id(st, id)

    cond do
      r == nil or r["state"] != "running" ->
        {:noreply, st}

      true ->
        case read_result(r) do
          {:done, res} ->
            decl = read(st).actions[r["name"]] || %{name: r["name"], health: nil, restart_root: false, restart_hosts: "none"}
            append_out(r)
            {:noreply, finish(st, id, decl, res)}

          _ ->
            if System.monotonic_time(:millisecond) < deadline do
              Process.send_after(self(), {:poll_result, id, deadline}, st.handoff_poll_ms)
              {:noreply, st}
            else
              st = abort_run(st, r, "#{r["summary"]} ✗ aborted (the restart it started never reported back; state unknown)")
              {:noreply, drain(%{st | live: Map.delete(st.live, r["name"])} |> save(), r["name"])}
            end
        end
    end
  end
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def handle_cast({:hold, true}, st), do: {:noreply, %{st | held: true}}
  def handle_cast({:hold, false}, st), do: {:noreply, release_held(%{st | held: false})}

  defp release_held(%{held: true} = st), do: st
  defp release_held(st) do
    st.queued |> Enum.filter(&(&1["behind"] == @hold_id)) |> Enum.map(& &1["name"]) |> Enum.uniq()
    |> Enum.reduce(st, &drain(&2, &1))
  end

  defp finish(st, id, decl, res) do
    run = run_by_id(st, id)
    line = Runner.outcome_line(run["summary"], res, decl.health != nil)
    append_log(run["log"], "# #{line}")

    # B63: one restart per deploy: the manager relaunches once (below, last); session daemons
    # hot-swap to a changed binary on their own when idle (no bg task), never a second restart
    cond do
      res.ok and decl.restart_root and decl.restart_hosts != "none" ->
        append_log(run["log"], "# session hosts restart once, with the root relaunch (each daemon swaps when idle)")
      res.ok and decl.restart_hosts != "none" ->
        append_log(run["log"], "# restart_hosts=#{decl.restart_hosts}: session daemons swap to the new binary when idle")
      true -> :ok
    end

    emit(st, "intent.completed", run["session"], intent_end(run["intent"], if(res.ok, do: "ok", else: "failed")), line)

    steps =
      Enum.map_join(res.steps, " · ", fn s ->
        "#{if s.ok, do: "✓", else: "✗"} #{s.step} (#{:erlang.float_to_binary(s.ms / 1000, decimals: 1)}s#{if s[:note], do: ", #{s.note}"})"
      end)

    post = call(st, :post, [%{"takeaway" => trunc(line, 200), "level" => "milestone", "text" => "#{steps}\n\nrequested by #{run["session_name"]}",
                              "attachments" => [%{"path" => run["log"], "caption" => "log #{id}"}]}, run["session"]])

    run = Map.merge(run, %{"state" => "done", "ended_at" => iso(st), "outcome" => res.outcome, "line" => line, "post" => post})
    st = %{put_run(st, run) | live: Map.delete(st.live, decl.name)} |> save()

    tail =
      if res.ok do
        ""
      else
        case File.read(run["log"]) do
          {:ok, t} -> "\n\nLast log lines:\n" <> (t |> String.trim() |> String.split("\n") |> Enum.take(-12) |> Enum.join("\n"))
          _ -> ""
        end
      end

    text = "[polianka action] #{line}#{if post, do: " (post #{post})"}. Log: #{rel(st, run["log"])}.#{if !res.ok, do: " Don't re-run it blindly: read the log and decide, or tell Lili."}#{tail}"
    reqs = requesters(run)
    for r <- reqs, do: note(st, r["sid"], text)

    unless Enum.any?(reqs, &(&1["sid"] == st.root_sid)),
      do: manager_line(st, run["session"], "[polianka action] #{line} (requested by #{Enum.map_join(reqs, ", ", & &1["name"])}#{if post, do: "; post #{post}"}).")

    st = drain(st, decl.name)
    # last, so the messages that report this deploy are already queued ahead of the relaunch
    if res.ok and decl.restart_root, do: call(st, :restart_root, [run["session"], "action #{decl.name}"])
    st
  end

  # ------------------------------------------------------------------ helpers

  @doc """
  #6 (TS refuseUnlanded): `deploy` ships only what is on the repo's main line. For each known
  repo where `ref` resolves, the commit must be an ancestor of the main line: `origin/HEAD`,
  else a local `main`, else `master` (never the checked-out branch). `:ok` or `{:refused, msg}`.
  """
  def landed_check(git, repos, ref) do
    Enum.reduce_while(repos, :ok, fn repo, ok ->
      case git.(repo, ["rev-parse", "--verify", "-q", ref <> "^{commit}"]) do
        {sha, 0} when is_binary(sha) and sha != "" ->
          sha = String.trim(sha)
          main = main_line(git, repo)

          if main && match?({_, 0}, git.(repo, ["merge-base", "--is-ancestor", sha, main])),
            do: {:halt, :ok},
            else: {:halt, {:refused, "deploy refused: #{ref} (#{String.slice(sha, 0, 10)}) is not on #{main || "main"}, so it is not landed. Next: land it first — hub_worktree{op:\"land\", name:\"<your worktree>\", tests:\"<what you ran>\"} — then request the deploy again with the landed sha (or main). Only landed commits ship."}}

        _ ->
          {:cont, ok}
      end
    end)
  end

  defp main_line(git, repo) do
    case git.(repo, ["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"]) do
      {m, 0} when m != "" -> String.trim(m)
      _ -> Enum.find(["main", "master"], &match?({_, 0}, git.(repo, ["rev-parse", "--verify", "-q", "refs/heads/" <> &1])))
    end
  end

  defp read(st), do: Decl.read_file(Path.join(st.repo, ".pi/hub.json"))

  defp live_run(st, name), do: (id = st.live[name]) && run_by_id(st, id)
  defp run_by_id(st, id), do: Enum.find(st.runs, &(&1["id"] == id))
  defp put_run(st, r), do: %{st | runs: Enum.map(st.runs, &if(&1["id"] == r["id"], do: r, else: &1))}
  defp requesters(r), do: if((r["requesters"] || []) != [], do: r["requesters"], else: [%{"sid" => r["session"], "name" => r["session_name"], "ask" => r["ask"]}])

  defp intent_end(intent, outcome), do: %{"intent" => intent, "outcome" => outcome, "exit" => nil, "extracted" => %{}, "note" => nil}

  defp cmd_hash(cmd) do
    norm = cmd |> String.split() |> Enum.join(" ")
    "sha1:" <> (:crypto.hash(:sha, norm) |> Base.encode16(case: :lower))
  end

  defp who(st, sid) do
    cond do
      sid != nil and sid == st.root_sid -> %{name: "manager", mode: "manager", manager: true}
      true ->
        case call(st, :who, [sid]) do
          nil -> nil
          m -> %{name: m[:name] || sid, mode: m[:mode], manager: m[:manager] == true}
        end
    end
    |> then(fn
      %{manager: true} = w -> %{w | mode: Decl.requester_mode(true, w.mode, nil)}
      w -> w
    end)
  end

  defp emit(st, type, node, payload, takeaway), do: call(st, :emit, [type, node, payload, takeaway && trunc(takeaway, 200)])
  defp note(st, sid, text, wake \\ true), do: call(st, :note, [sid, text, wake])
  defp manager_line(st, sid, text), do: if(sid != st.root_sid, do: call(st, :manager_line, [sid, text]))

  # a failing dep never takes the runtime down (TS: try/catch around every side effect)
  defp call(st, dep, args) do
    try do
      apply(Map.fetch!(st.deps, dep), args)
    rescue
      e -> Logger.warning("actions #{dep}: #{Exception.message(e)}"); nil
    catch
      :exit, r -> Logger.warning("actions #{dep}: exit #{inspect(r)}"); nil
    end
  end

  defp append_log(nil, _), do: :ok
  defp append_log(f, s), do: (File.mkdir_p(Path.dirname(f)); File.write(f, s <> "\n", [:append]))

  defp rel(st, f), do: Path.relative_to(f || "", st.repo)
  defp now(st), do: st.deps.now_ms.()
  defp iso(st), do: iso_ms(now(st))
  defp iso_ms(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp ms_of(t) do
    case DateTime.from_iso8601(to_string(t)) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  defp to_num(n) when is_number(n), do: n
  defp to_num(s), do: (case Float.parse(to_string(s)) do {f, _} -> f; _ -> 0 end)

  defp new_id(prefix), do: "#{prefix}_#{:erlang.unique_integer([:positive]) |> Integer.to_string(36) |> String.downcase()}#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

  defp trunc(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)

  defp default_deps, do: Polianka.Actions.Defaults.deps()

  # ------------------------------------------------------------------ handed-over outcomes (restart path)

  @doc false
  def result_path(log), do: String.replace_suffix(log, ".log", ".result.json")

  # nil: no handover; :pending: the outcome comes later; {:done, res}: the finisher's verdict as a runner result
  @doc false
  def read_result(%{"log" => log}) when is_binary(log) do
    with {:ok, bin} <- File.read(result_path(log)),
         {:ok, %{} = m} <- (try do {:ok, JSON.decode!(bin)} rescue _ -> :error end) do
      case m do
        %{"state" => "done"} ->
          ok = m["ok"] == true
          ms = if is_integer(m["ms"]), do: m["ms"], else: 0
          step = %{step: "restart", ok: ok, ms: ms, note: m["line"] || "finished after the node restart"}
          {:done, %{ok: ok, outcome: if(ok, do: "ok", else: "failed"), failed_at: if(ok, do: nil, else: "run"), steps: [step], previous_ref: nil, ms: ms}}

        %{"state" => _} -> :pending
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def read_result(_), do: nil

  defp append_out(%{"log" => log}) do
    case File.read(result_path(log) <> ".out") do
      {:ok, out} -> append_log(log, String.trim_trailing(out))
      _ -> :ok
    end
  end

end
