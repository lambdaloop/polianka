defmodule PoliankaWeb.InboxLive do
  @moduledoc """
  /inbox : open inbox items across topics (port of TS inbox.html/_inbox_item.html). Snooze (1 h / until tomorrow),
  Dismiss (not for open asks), Continue for a stopped turn (the follow-up shows its message state, Resend when not sent). Dismissed/snoozed state is Lili's (InboxLive.Human).
  Asks are answered on their session page.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.Folded
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.InboxLive.{Human, Sent}

  @kind %{
    "ask" => "Question",
    "turn_error" => "Error",
    "result" => "Result to review",
    "ledger" => "Note",
    "proposal" => "Suggestion",
    "watch" => "Job",
    "dialog" => "Question",
    "guard" => "Check",
    "report" => "Blocked"
  }
  @folded_tables ~w(inbox_items asks sessions topics)
  @rank %{"now" => 3, "soon" => 2, "fyi" => 1}

  @impl true
  def mount(params, session, socket) do
    only = Pages.param(params, session, "topic")

    {:ok,
     socket
     |> assign(
       only: blank(only),
       load_error: nil,
       flash_msg: nil,
       sent: [],
       page_title: "Questions",
       subscribed: MapSet.new()
     )
     |> load()}
  end

  defp all_live?(socket), do: (t = socket.assigns[:tids]) != nil and t != [] and Enum.all?(t, &Folded.live?/1)

  defp assigned(ts, items, asks, snames) do
    sections(items, Map.values(asks), snames) |> Map.put(:tids, Enum.map(ts, &g(&1, :id)))
  end

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  defp load(socket) do
    case Pages.read(:topics, []) do
      {:ok, ts} ->
        ts = Enum.reject(ts, &(g(&1, :archived) in [true, 1]))
        ts = if t = socket.assigns.only, do: Enum.filter(ts, &(g(&1, :id) == t)), else: ts
        socket = subscribe_new(socket, ts)
        names = Map.new(ts, &{g(&1, :id), g(&1, :title) || g(&1, :slug) || g(&1, :id)})
        build(socket, ts, names)

      {:error, why} ->
        assign(socket, sections([], [], %{}) |> Map.put(:load_error, Pages.format_err(why)))
    end
  end

  # load/1 runs on every event and action: subscribe only to topics not yet subscribed, or each reload
  # would add one more subscription per topic and every event would arrive (and reload) once per past reload
  defp subscribe_new(socket, ts) do
    if connected?(socket) do
      done = socket.assigns.subscribed
      new = ts |> Enum.map(&g(&1, :id)) |> Enum.reject(&MapSet.member?(done, &1))
      for tid <- new, do: Pages.subscribe("topic:" <> tid)
      assign(socket, :subscribed, Enum.into(new, done))
    else
      socket
    end
  end

  defp build(socket, ts, names) do
    socket |> assign(model_of(ts, names))
  end

  @doc "The open decisions and approvals across all topics (the Needs you page): `sections/3` plus `:tids`."
  def model(only \\ nil) do
    case Pages.read(:topics, []) do
      {:ok, ts} ->
        ts = Enum.reject(ts, &(g(&1, :archived) in [true, 1]))
        ts = if only, do: Enum.filter(ts, &(g(&1, :id) == only)), else: ts
        names = Map.new(ts, &{g(&1, :id), g(&1, :title) || g(&1, :slug) || g(&1, :id)})
        {:ok, model_of(ts, names)}

      {:error, why} ->
        {:error, Pages.format_err(why)}
    end
  end

  defp model_of(ts, names) do
    human = Human.all()

    per =
      Enum.map(ts, fn t ->
        tid = g(t, :id)
        items = Enum.map(rows(tid, "inbox_items"), &Map.put_new(&1, "topic", tid))
        {items, Enum.map(rows(tid, "asks"), &Map.put_new(&1, "topic", tid)), rows(tid, "sessions")}
      end)

    asks = Map.new(Enum.flat_map(per, &elem(&1, 1)), &{&1["id"], &1})
    snames = Map.new(Enum.flat_map(per, &elem(&1, 2)), &{&1["id"], &1["name"]})

    items =
      per
      |> Enum.flat_map(&elem(&1, 0))
      |> visible(human)
      |> decorate(asks, names, snames)
      |> Enum.reject(&manager_routed?(&1["ask"]))

    assigned(ts, items, asks, snames)
  end

  defp decorate(items, asks, names, snames) do
    items
    |> PoliankaWeb.TopicLive.Overview.latest_versions()
    |> Enum.map(fn it ->
      ask = if it["source_type"] in ["ask", "dialog"], do: asks[it["source_id"]]

      it
      |> Map.put("topic_name", names[it["topic"]] || it["topic"])
      |> Map.put("ask", ask)
      |> Map.put("node_name", snames[it["node"]])
      |> Map.put("type", card_type(it, ask))
    end)
  end

  defp rows(tid, table) do
    case Pages.read(:table, [tid, table]) do
      {:ok, rows} when is_list(rows) -> rows
      _ -> []
    end
  rescue
    _ -> []
  end

  @doc """
  The Needs you page model (spec 2.5): Decide cards, one Approve group, Problem cards (one per incident),
  then dim "Decided for you today" lines (assumptions) and answered decisions. Non-blocking items are not shown.
  """
  def sections(items, asks, snames, now \\ System.os_time(:second)) do
    by = Enum.group_by(items, & &1["type"])

    %{
      items: items,
      decide: by[:decide] || [],
      approve: by[:approve] || [],
      problems: problems(by[:problem] || []),
      assumed: Enum.filter(by[:assumed] || [], &recent?(&1["created_at"], now)),
      answered: answered(asks, snames, now),
      quiet: length(by[nil] || [])
    }
  end

  # answered decisions of the last day: not an approval or an ask the manager answered
  defp answered(asks, snames, now) do
    asks
    |> Enum.filter(
      &(&1["status"] == "answered" and recent?(&1["closed_at"] || &1["created_at"], now) and not approval?(&1) and
          not manager_routed?(&1))
    )
    |> Enum.sort_by(&(&1["closed_at"] || ""), :desc)
    |> Enum.map(
      &%{id: &1["id"], take: &1["takeaway"], ans: answer_label(&1), node: &1["node"], name: snames[&1["node"]]}
    )
  end

  @doc "Open items Lili hasn't dismissed or snoozed, most urgent first."
  def visible(rows, human, now \\ System.os_time(:second)) do
    rows
    |> Enum.filter(&(&1["state"] == "open" and not Human.hidden?(human, &1["id"], now)))
    |> Enum.sort_by(
      &{-Map.get(@rank, &1["floor_priority"] || &1["priority"], 0), -(&1["score"] || 0), &1["created_at"] || ""}
    )
  end

  @irreversible ~w(data_delete publish upload)

  @doc "Card type from the event, not the agent: :decide | :approve | :problem | :assumed | nil (not blocking)."
  def card_type(it, ask \\ nil)
  def card_type(%{"subkind" => "ledger:assumption"}, _), do: :assumed

  def card_type(%{"source_type" => t}, ask) when t in ["ask", "dialog"] do
    cond do
      manager_routed?(ask) -> nil
      approval?(ask) -> :approve
      true -> :decide
    end
  end

  def card_type(%{"source_type" => t}, _) when t in ["proposal", "ledger"], do: :approve
  def card_type(%{"source_type" => t}, _) when t in ["turn_error", "guard", "report"], do: :problem

  def card_type(%{"source_type" => "watch", "subkind" => s}, _)
      when s in ~w(watch:failed watch:stalled watch:error watch:guard), do: :problem

  def card_type(_, _), do: nil

  @doc "An ask the topic's approval mode sends to the manager (access.route or route is manager): no Decide card for Lili."
  defdelegate manager_routed?(a), to: Polianka.Projection.Inbox

  @doc "An approval (session start, access, roots, a run or deploy, a spec or fix review); irreversible gates stay Decide."
  def approval?(%{} = a) do
    not irreversible?(a) and (is_map(a["access"]) or a["kind"] == "review" or is_map(a["gate"]))
  end

  def approval?(_), do: false

  def irreversible?(%{} = a), do: to_string(a["irreversible_class"]) in @irreversible
  def irreversible?(_), do: false

  @doc "The option Allow (and Allow all) answers with, nil when the card has none."
  def allow_option(%{} = a), do: Enum.find(~w(start allow approve), &(&1 in opt_ids(a)))
  def allow_option(_), do: nil

  defp opt_ids(a), do: for(%{"id" => id} <- List.wrap(a["options"]), do: id)

  def approve_label(%{"ask" => %{} = a}) do
    cond do
      match?(%{"op" => "start"}, a["access"]) -> "Start"
      match?(%{"op" => "project_roots"}, a["access"]) -> "Roots"
      match?(%{"op" => "topic_grant"}, a["access"]) -> "Topic access"
      match?(%{"op" => "settings"}, a["access"]) -> "Settings"
      is_map(a["access"]) -> "Access"
      is_map(a["gate"]) -> "Run"
      a["kind"] == "review" -> "Spec"
      true -> "Approve"
    end
  end

  def approve_label(%{"source_type" => "ledger"}), do: "Ledger"
  def approve_label(_), do: "Proposal"

  @doc "The recommended option's label, if the ask names one."
  def recommended(%{} = a) do
    r = a["recommended"]
    if r not in [nil, ""], do: Enum.find_value(List.wrap(a["options"]), r, &(&1["id"] == r && (&1["label"] || r)))
  end

  def recommended(_), do: nil

  defp answer_label(a) do
    ans = a["answer"]
    o = is_map(ans) && ans["option"]

    cond do
      is_binary(o) -> Enum.find_value(List.wrap(a["options"]), o, &(&1["id"] == o && (&1["label"] || o)))
      is_map(ans) and is_binary(ans["text"]) -> ans["text"]
      is_binary(ans) -> ans
      true -> nil
    end
  end

  @doc "Problems: one card per incident (same source type and error signature across sessions)."
  def problems(items) do
    items
    |> Enum.group_by(&{&1["source_type"], signature(&1["takeaway"])})
    |> Enum.map(fn {_, [h | _] = ms} ->
      %{id: h["id"], head: h, members: ms, ids: Enum.map_join(ms, ",", & &1["id"])}
    end)
    |> Enum.sort_by(&Enum.find_index(items, fn i -> i["id"] == &1.id end))
  end

  @doc "An error signature: lowercased, ids, hex and numbers masked."
  def signature(t) do
    to_string(t)
    |> String.downcase()
    |> String.replace(~r/\b[0-9a-z]*\d[0-9a-z_-]*\b/, "#")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 80)
  end

  defp recent?(iso, now) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, d, _} -> now - DateTime.to_unix(d) < 86_400
      _ -> false
    end
  end

  defp recent?(_, _), do: false

  @doc "An assumption made for a decided-while-away (or timed-out) ask: ✓ keeps it as Lili's answer."
  def assumption?(it),
    do: it["source_type"] == "ledger" and it["subkind"] == "ledger:assumption" and is_binary(it["source_id"])

  def kind(%{"subkind" => "ledger:assumption"}), do: "Assumed"
  def kind(it), do: Map.get(@kind, it["source_type"], String.replace(to_string(it["source_type"]), "_", " "))

  @impl true
  def handle_event(ev, %{"iid" => iids, "tid" => tid} = p, socket) when ev in ~w(dismiss snooze continue) do
    {fun, ok} = inbox_action(ev, tid, p)
    {msgs, socket} = Enum.map_reduce(String.split(iids, ",", trim: true), socket, &act_on(&1, &2, ev, fun, ok, tid))
    {:noreply, socket |> assign(:flash_msg, Enum.find(msgs, ok, &(&1 != ok))) |> load()}
  end

  def handle_event("resend", %{"cid" => cid}, socket) do
    {socket, msg} = Sent.resend(socket, cid)
    {:noreply, assign(socket, :flash_msg, msg)}
  end

  def handle_event("answer", %{"aid" => aid, "option" => o} = p, socket) do
    {:noreply, socket |> assign(:flash_msg, answer(aid, o, p["tid"])) |> load()}
  end

  def handle_event("allow", %{"aid" => aid}, socket) do
    {:noreply, socket |> assign(:flash_msg, allow(socket.assigns.approve, [aid])) |> load()}
  end

  def handle_event("allow_all", _, socket) do
    ids = for it <- socket.assigns.approve, allow_option(it["ask"]), do: it["ask"]["id"]
    {:noreply, socket |> assign(:flash_msg, allow(socket.assigns.approve, ids)) |> load()}
  end

  def handle_event("keep", %{"lid" => lid, "tid" => tid}, socket) do
    msg =
      case Pages.action(:keep_assumption, [lid, [topic: tid]]) do
        {:ok, _} -> "Kept."
        {:error, {_, why}} when is_binary(why) -> "Failed: " <> why
        {:error, why} -> "Failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  defp inbox_action("dismiss", tid, _p), do: {fn iid -> {:dismiss_inbox, [iid, [topic: tid]]} end, "Dismissed."}

  defp inbox_action("snooze", tid, p),
    do: {fn iid -> {:snooze_inbox, [iid, [topic: tid, hours: hours(p["hours"])]]} end, "Snoozed."}

  defp inbox_action("continue", tid, _p),
    do: {fn iid -> {:continue_inbox, [iid, [topic: tid, idem_key: Pages.idem_key()]]} end, "Sent: resume."}

  defp run(act, ok), do: act |> run_full(ok) |> elem(0)

  defp run_full({fun, args}, ok) do
    case Pages.action(fun, args) do
      {:ok, _} = res -> {ok, res}
      {:error, {_, why}} when is_binary(why) -> {"Failed: " <> why, nil}
      {:error, why} -> {"Failed: " <> Pages.format_err(why), nil}
    end
  end

  # a Continue's command is remembered with its session, to show its message state
  defp act_on(iid, socket, "continue", fun, ok, tid) do
    {msg, res} = run_full(fun.(iid), ok)
    nid = for(pr <- socket.assigns.problems, m <- pr.members, m["id"] == iid, do: m["node"]) |> List.first()
    {msg, remember(res, socket, nid, tid)}
  end

  defp act_on(iid, socket, _ev, fun, ok, _tid), do: {run(fun.(iid), ok), socket}

  defp remember({:ok, cid}, socket, nid, tid), do: Sent.add(socket, cid, nid, tid)
  defp remember(_res, socket, _nid, _tid), do: socket

  @doc "Answer an ask with one of its options; returns the message line (\"Answered.\" or \"Failed: ...\")."
  def answer(aid, option, tid) do
    run(
      {:answer_ask, [aid, %{"option" => option}, [topic: tid, idem_key: "needs-answer:#{aid}:#{option}"]]},
      "Answered."
    )
  end

  @doc "Answer approval cards with their allow option; a start card confirms the proposal sha it shows."
  def allow(rows, aids) do
    msgs =
      for it <- rows, a = it["ask"], is_map(a), a["id"] in aids, o = allow_option(a), o != nil do
        sha = if o == "start", do: start_sha(a)

        run(
          {:answer_ask,
           [a["id"], %{"option" => o, "sha" => sha}, [topic: it["topic"], idem_key: "needs-allow:#{a["id"]}:#{o}"]]},
          "Allowed."
        )
      end

    case msgs do
      [] -> "Nothing to allow."
      _ -> Enum.find(msgs, "Allowed #{length(msgs)}.", &(&1 != "Allowed."))
    end
  end

  defp start_sha(a) do
    case PoliankaWeb.Components.StartCard.load(a["id"], topic: a["topic"]) do
      {:ok, v} -> v.prop && v.prop.sha
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc "Needs-you count line: how many items block on Lili."
  def nd_count(d, a, p) do
    n = length(List.wrap(d)) + length(List.wrap(a)) + length(List.wrap(p))
    if n == 1, do: "1 item blocks on you", else: "#{n} items block on you"
  end

  defp opts(%{} = a), do: Enum.filter(List.wrap(a["options"]), &is_map/1)
  defp opts(_), do: []

  defp ids_of(ms, t), do: ms |> Enum.filter(&(&1["source_type"] == t)) |> Enum.map_join(",", & &1["id"])

  defp hours(h) do
    case Float.parse(to_string(h || "1")) do
      {n, _} when n > 0 -> n
      _ -> 1
    end
  end

  @impl true
  def handle_info({:events, evs}, socket) do
    socket = if Sent.status_event?(evs), do: Sent.refresh(socket), else: socket
    {:noreply, if(all_live?(socket), do: socket, else: load(socket))}
  end

  # table-driven reload (Folded.live?): only when the changed tables feed an inbox row
  def handle_info({:folded, _seq, tables, keys}, socket) do
    if all_live?(socket) and Folded.touches_keys?(tables, keys, @folded_tables),
      do: {:noreply, load(socket)},
      else: {:noreply, socket}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @only}>
    <div id="inbox" class="narrow">
      <div class="page-head ov-head"><div><div class="rp-crumb">{if @only, do: "This topic", else: "All topics"}</div><h1 class="rp-title">Needs you</h1>
        <div class="sub" id="nd-count">{nd_count(@decide, @approve, @problems)} · approvals the manager can make are not listed</div></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <Sent.list sent={@sent} />

      <.decide_items decide={@decide} />
      <.approve_list :if={@approve != []} approve={@approve} />
      <.problem_items problems={@problems} />
      <p :if={@decide == [] and @approve == [] and @problems == [] and @assumed == []} class="empty muted">Nothing needs you.</p>

      <%!-- R13: an ask with no answer in 10 min went ahead with its recommendation; it stays open here until she keeps or changes it --%>
      <.assumed_list :if={@assumed != []} assumed={@assumed} />
      <section :if={@answered != []} id="nd-answered" class="nd-dim">
        <div class="nd-h">Answered today</div>
        <div :for={a <- @answered} class="nd-line" id={"done-#{a.id}"}>
          <span class="nd-t" title={a.take}>{a.take}</span><span class="nd-ans">→ {a.ans}</span>
          <a :if={a.node} class="nd-who" href={"/n/#{a.node}"}>{a.name || "session"}</a>
        </div>
      </section>
      <p :if={@quiet > 0} class="small muted" id="nd-quiet">{@quiet} non-blocking updates are on the session reports.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :decide, :any, default: nil

  defp decide_items(assigns) do
    ~H"""
    <div :for={it <- @decide} class="inbox-item" id={"ii-#{it["id"]}"}>
      <div class={["card nd-dec", irreversible?(it["ask"]) && "nd-irr"]}>
        <div class="meta">
          <span class="level now">{if irreversible?(it["ask"]), do: "Decide · irreversible", else: "Decide"}</span>
          <a href={"/t/#{it["topic"]}"}>{it["topic_name"]}</a>
          <span :if={it["node"]}>› <a href={"/n/#{it["node"]}"}>{it["node_name"] || "session"}</a></span>
          <span class="sep"></span><span>{ago(it["created_at"])}</span>
        </div>
        <div class="take">{it["takeaway"]}</div>
        <details :if={is_map(it["ask"]) and (it["ask"]["body"] || "") != ""} class="nd-why"><summary>why ▸</summary>
          <div class="small">{it["ask"]["body"]}</div></details>
        <div class="btn-row">
          <button :for={o <- opts(it["ask"])} class={["btn", o["id"] == (it["ask"] || %{})["recommended"] && "primary"]}
            phx-click="answer" phx-value-aid={it["ask"]["id"]} phx-value-tid={it["topic"]} phx-value-option={o["id"]}
            id={"ans-#{it["id"]}-#{o["id"]}"} title={o["consequence"]}>{o["label"] || o["id"]}{if o["id"] == it["ask"]["recommended"], do: " · recommended"}</button>
          <a :if={it["node"]} class={["btn", opts(it["ask"]) == [] && "primary"]} href={"/n/#{it["node"]}"}>{if opts(it["ask"]) == [], do: "Answer", else: "Open"}</a>
          <button class="btn" phx-click="snooze" phx-value-iid={it["id"]} phx-value-tid={it["topic"]} phx-value-hours="1"
            id={"snooze-#{it["id"]}"}>Snooze 1h</button>
        </div>
      </div>
    </div>
    """
  end

  attr :approve, :any, default: nil

  defp approve_list(assigns) do
    ~H"""
    <section id="nd-approve" class="card nd-appr">
      <div class="meta"><span class="level">Approve · {length(@approve)}</span><span class="sep"></span>
        <button :if={Enum.any?(@approve, &allow_option(&1["ask"]))} class="btn primary" phx-click="allow_all" id="allow-all">Allow all</button></div>
      <div :for={it <- @approve} class="nd-row" id={"ii-#{it["id"]}"}>
        <span class="nd-tag">{approve_label(it)}</span>
        <a class="nd-t" href={if(it["node"], do: "/n/#{it["node"]}", else: "/t/#{it["topic"]}")} title={it["takeaway"]}>{it["takeaway"]}</a>
        <span class="nd-who">{it["node_name"] || it["topic_name"]}</span>
        <button :if={allow_option(it["ask"])} class="btn" phx-click="allow" phx-value-aid={it["ask"]["id"]} id={"allow-#{it["id"]}"}>Allow</button>
        <button :if={assumption?(it)} class="btn" phx-click="keep" phx-value-iid={it["id"]} phx-value-lid={it["source_id"]}
          phx-value-tid={it["topic"]} id={"keep-#{it["id"]}"}>✓ Fine</button>
        <button :if={it["source_type"] not in ["ask", "dialog"]} class="btn" phx-click="dismiss" phx-value-iid={it["id"]}
          phx-value-tid={it["topic"]} id={"dismiss-#{it["id"]}"}>Dismiss</button>
      </div>
    </section>
    """
  end

  attr :problems, :any, default: nil

  defp problem_items(assigns) do
    ~H"""
    <div :for={p <- @problems} class="inbox-item" id={"ii-#{p.id}"}>
      <div class="card nd-prob">
        <div class="meta">
          <span class="level">Problem{if length(p.members) > 1, do: " · #{length(p.members)} sessions"}</span>
          <a href={"/t/#{p.head["topic"]}"}>{p.head["topic_name"]}</a>
          <span class="sep"></span><span>{ago(p.head["created_at"])}</span>
        </div>
        <div class="take">{p.head["takeaway"]}</div>
        <div class="small muted">hit: <a :for={m <- p.members} :if={m["node"]} href={"/n/#{m["node"]}"} class="nd-hit">{m["node_name"] || "session"}</a></div>
        <div class="btn-row">
          <button :if={Enum.any?(p.members, &(&1["source_type"] == "turn_error" and &1["node"]))} class="btn primary" phx-click="continue"
            phx-value-iid={ids_of(p.members, "turn_error")} phx-value-tid={p.head["topic"]} id={"continue-#{p.id}"}>Continue</button>
          <button class="btn" phx-click="snooze" phx-value-iid={p.ids} phx-value-tid={p.head["topic"]} phx-value-hours="1" id={"snooze-#{p.id}"}>Snooze 1h</button>
          <button class="btn" phx-click="dismiss" phx-value-iid={p.ids} phx-value-tid={p.head["topic"]} id={"dismiss-#{p.id}"}>Dismiss</button>
        </div>
      </div>
    </div>
    """
  end

  attr :assumed, :any, default: nil

  defp assumed_list(assigns) do
    ~H"""
    <section id="nd-assumed" class="nd-went">
      <div class="nd-h">Went ahead without an answer</div>
      <div :for={it <- @assumed} class="nd-line" id={"ii-#{it["id"]}"}>
        <span class="nd-t" title={it["takeaway"]}>{it["takeaway"]}</span>
        <span class="nd-who">{it["node_name"]}</span>
        <button class="btn sm" phx-click="keep" phx-value-iid={it["id"]} phx-value-lid={it["source_id"]}
          phx-value-tid={it["topic"]} id={"keep-#{it["id"]}"} title="That's fine: keep it as my answer">✓ Fine</button>
        <a :if={it["node"]} class="nd-undo" href={"/n/#{it["node"]}"}>change ›</a>
      </div>
    </section>
    """
  end
end
