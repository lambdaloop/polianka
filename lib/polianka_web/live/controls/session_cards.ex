defmodule PoliankaWeb.Controls.SessionCards do
  @moduledoc """
  The session page's "decide" cards and card buttons (parity rows 94, 98, 99, 100). One per page, dom id `sx`:
  transcript cards elsewhere on the page send their buttons here with `phx-target="#sx"`.

    * assumptions made while Lili was away (ledger type `assumption`, active): one muted line in the chat
      ("assumed: …") with ✓ (fine: `Actions.keep_assumption`, recorded as Lili's answer, dismisses it). Tapping the
      line pops up the question (body, every option with its consequence, the assumed one marked, free text when
      allowed): the assumed option keeps it, another option or text → `Actions.override_assumption`.
      Never a card (Lili: no "decided while you were away" cards).
    * intents in doubt (outcome unknown / aborted, no verdict): Happened / Didn't happen / Unknown →
      `Actions.resolve_intent` (TS watches.html)
    * events from cards: `withdraw` (an answered-on-the-web ask, TS _ask_card.html "Withdraw my answer") →
      `Actions.withdraw_ask`; `revoke` (a granted line) → `Actions.revoke_policy`

  Mount: `<.live_component module={PoliankaWeb.Controls.SessionCards} id="sx" nid={@nid} tid={@tid} root={@root} />`.
  Assigns are read with `Map.get` so a hot load over an older shape renders nothing rather than crashing.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.Components.Data

  @impl true
  def mount(socket),
    do:
      {:ok,
       assign(socket, assumptions: [], intents: [], msg: nil, other: nil, pop: nil, review: false, done: MapSet.new())}

  @impl true
  def update(assigns, socket) do
    # parent re-renders (streaming) must not re-read the tables: load on first mount, a page change or a new `rev`
    key = {Map.get(assigns, :nid), Map.get(assigns, :tid), Map.get(assigns, :rev)}
    stale = Map.get(socket.assigns, :key) != key

    socket =
      assign(socket,
        key: key,
        nid: Map.get(assigns, :nid),
        tid: Map.get(assigns, :tid),
        root: Map.get(assigns, :root, false) == true
      )

    {:ok, if(stale, do: start_load(socket), else: socket)}
  end

  # the reads cost 0.2-0.4 s: a connected page loads them off the render, a dead render and tests read inline
  defp start_load(socket) do
    a = socket.assigns

    if connected?(socket) and is_binary(a.tid) do
      key = a.key
      socket |> assign(assumptions: [], intents: []) |> start_async(:load, fn -> {key, fetch(a)} end)
    else
      load(socket)
    end
  end

  @impl true
  def handle_async(:load, {:ok, {key, {ass, ints}}}, socket),
    do: {:noreply, if(socket.assigns.key == key, do: assign(socket, assumptions: ass, intents: ints), else: socket)}

  def handle_async(:load, _failed, socket), do: {:noreply, socket}

  @doc false
  def load(socket) do
    if is_binary(socket.assigns.tid) do
      {ass, ints} = fetch(socket.assigns)
      assign(socket, assumptions: ass, intents: ints)
    else
      socket
    end
  end

  defp fetch(%{tid: tid, nid: nid, root: root}) do
    sess = sessions_by_id(tid)
    {assumptions(tid, nid, root, sess), intents(tid, nid, root)}
  end

  defp sessions_by_id(tid) do
    case session_rows(tid) do
      {:ok, l} when is_list(l) -> Map.new(l, &{to_string(g(&1, :id)), &1})
      _ -> %{}
    end
  end

  defp assumptions(tid, nid, root, sess) do
    case Data.read(:ledger, [tid, [status: "active"]]) do
      {:ok, l} when is_list(l) ->
        l
        |> Enum.filter(&(g(&1, :type) == "assumption" and assumption_here?(&1, nid, root, sess)))
        |> Enum.map(&Map.put(&1, "from", from_name(&1, nid, sess)))

      _ ->
        []
    end
  end

  defp intents(tid, nid, root) do
    mine = fn r -> root or to_string(g(r, :node) || g(r, :session) || "") in [to_string(nid), ""] end

    case Data.read(:table, [tid, "intents"]) do
      {:ok, l} when is_list(l) -> Enum.filter(l, &(doubt?(&1) and mine.(&1)))
      _ -> []
    end
  end

  # only the columns the cards read; a stub or old node without the projection answers the whole table
  defp session_rows(tid) do
    case Data.read(:table, [tid, "sessions", [fields: ~w(id parent name title)]]) do
      {:error, _} -> Data.read(:table, [tid, "sessions"])
      ok -> ok
    end
  end

  @doc """
  An assumption shows only in the session that made it and in that session's manager (its parent; the topic
  manager for top-level sessions and for entries without a session).
  """
  def assumption_here?(a, nid, root, sess) do
    owner = to_string(g(a, :by_node) || g(a, :node) || "")
    parent = to_string(g(sess[owner] || %{}, :parent) || "")
    nid = to_string(nid)

    cond do
      owner == "" -> root
      owner == nid -> true
      parent == nid -> true
      parent == "" -> root and owner != nid
      true -> false
    end
  end

  # the session it came from, named when shown in a manager (not in the session's own chat)
  defp from_name(a, nid, sess) do
    owner = to_string(g(a, :by_node) || g(a, :node) || "")

    if owner in ["", to_string(nid)],
      do: nil,
      else:
        (
          s = sess[owner] || %{}
          g(s, :name) || g(s, :title) || owner
        )
  end

  @doc "An intent Lili can settle: it ended without a known outcome and nobody gave a verdict."
  def doubt?(i), do: g(i, :outcome) in ["unknown", "aborted"] and g(i, :verdict) in [nil, ""]

  @doc "An answered ask Lili answered on the web (so she can take it back)."
  def withdrawable?(a) do
    ans = g(a, :answer)

    ans =
      if is_binary(ans),
        do:
          (case JSON.decode(ans) do
             {:ok, %{} = m} -> m
             _ -> %{}
           end),
        else: ans || %{}

    to_string(g(a, :status)) == "answered" and (g(ans, :via) == "web" or g(a, :answered_via) == "web")
  end

  @impl true
  def handle_event("withdraw", %{"ask" => aid} = p, socket),
    do: act(socket, :withdraw_ask, [aid, topic(p, socket)], "ask:" <> aid, "Answer withdrawn.")

  def handle_event("revoke", %{"policy" => pid} = p, socket),
    do: act(socket, :revoke_policy, [pid, topic(p, socket)], "grant:" <> pid, "Grant revoked.")

  def handle_event("keep", %{"id" => lid}, socket),
    do: act(socket, :keep_assumption, [lid, [topic: socket.assigns.tid]], "as:" <> lid, "Kept.")

  def handle_event("override", %{"id" => lid, "option" => o}, socket),
    do: act(socket, :override_assumption, [lid, [topic: socket.assigns.tid, option: o]], "as:" <> lid, "Overridden.")

  def handle_event("override", %{"lid" => lid, "text" => t}, socket),
    do:
      act(
        assign(socket, other: nil),
        :override_assumption,
        [lid, [topic: socket.assigns.tid, text: t]],
        "as:" <> lid,
        "Overridden."
      )

  def handle_event("review", _, socket), do: {:noreply, assign(socket, review: !socket.assigns.review)}
  def handle_event("all_fine", _, socket), do: {:noreply, all_fine(socket)}

  def handle_event("other", %{"id" => lid}, socket), do: {:noreply, assign(socket, other: lid)}
  def handle_event("pop", %{"id" => lid}, socket), do: {:noreply, assign(socket, pop: lid)}
  def handle_event("unpop", _, socket), do: {:noreply, assign(socket, pop: nil)}

  def handle_event("intent", %{"id" => iid, "verdict" => v}, socket),
    do: act(socket, :resolve_intent, [iid, v, [topic: socket.assigns.tid]], "in:" <> iid, "Settled.")

  # keep every assumed answer still showing; one that fails stays with its error line
  defp all_fine(socket) do
    Enum.reduce(socket.assigns.assumptions, socket, fn a, s ->
      id = to_string(g(a, :id))

      if MapSet.member?(s.assigns.done, "as:" <> id),
        do: s,
        else: elem(act(s, :keep_assumption, [id, [topic: s.assigns.tid]], "as:" <> id, nil), 1)
    end)
  end

  defp topic(p, socket), do: [topic: (p["topic"] not in [nil, ""] && p["topic"]) || socket.assigns.tid]

  defp act(socket, fun, args, key, _ok) do
    case Data.act(fun, args) do
      # success needs no text: the card leaves the list (a lingering "Kept." read like a session message)
      {:ok, _} -> {:noreply, socket |> assign(msg: nil, pop: nil, done: MapSet.put(socket.assigns.done, key)) |> load()}
      {:error, r} -> {:noreply, assign(socket, msg: "Not done (#{PoliankaWeb.Controls.Helpers.err_text(r)}).")}
      _ -> {:noreply, assign(socket, msg: "Not done.")}
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        ass: Enum.reject(assigns.assumptions, &MapSet.member?(assigns.done, "as:#{g(&1, :id)}")),
        ints: Enum.reject(assigns.intents, &MapSet.member?(assigns.done, "in:#{g(&1, :id)}"))
      )

    ~H"""
    <div id="sx" class="sx">
      <div :if={@msg} class="sx-msg small muted" role="status">{@msg}</div>
      <.assumed ass={@ass} review={@review} myself={@myself} />
      <.pop_dialog :if={p = Enum.find(@ass, &(to_string(g(&1, :id)) == @pop))} p={p} myself={@myself} />
      <div :for={i <- @ints} class="card pcx sx-in" id={"sx-in-#{g(i, :id)}"}>
        <div class="meta pc-head"><span class="level">Did it happen?</span><span class="tiny muted">{g(i, :outcome)}</span></div>
        <div class="take"><strong>{g(i, :action)}</strong> {g(i, :summary) || g(i, :cmd)}</div>
        <div class="opts row">
          <button :for={{v, l} <- [{"happened", "Happened"}, {"did_not_happen", "Didn't happen"}, {"unknown", "Unknown"}]} type="button" class="btn"
            phx-click="intent" phx-value-id={g(i, :id)} phx-value-verdict={v} phx-target={@myself}>{l}</button>
        </div>
      </div>
    </div>
    """
  end

  attr :ass, :list, required: true
  attr :review, :boolean, default: false
  attr :myself, :any, required: true

  # the assumed answers: one bar (count, Review, All fine ✓) and, on Review, one row per answer
  defp assumed(assigns) do
    ~H"""
    <div :if={@ass != []} class="sx-bar" id="sx-bar">
      <span class="sx-bar-t"><span class="sx-dia" aria-hidden="true">◆</span> {length(@ass)} {if length(@ass) == 1, do: "answer", else: "answers"} I assumed<span class="sx-away"> while you were away</span></span>
      <button type="button" class="btn ghost tiny sx-rev" id="sx-review" phx-click="review" phx-target={@myself} aria-expanded={to_string(@review)}>{if @review, do: "Hide", else: "Review"}</button>
      <button type="button" class="btn ghost tiny sx-all" id="sx-allfine" phx-click="all_fine" phx-target={@myself} title="Keep every assumed answer">All fine ✓</button>
    </div>
    <div :if={@review and @ass != []} class="sx-rows" id="sx-rows">
      <div :for={a <- @ass} class="sx-as" id={"sx-as-#{g(a, :id)}"}>
        <div class="sx-as-h">
          <button type="button" class="sx-as-q" phx-click="pop" phx-value-id={g(a, :id)} phx-target={@myself} title="Open the question">{question(a)}</button>
          <span :if={a["from"]} class="sx-from small muted">from {a["from"]}</span>
          <span :if={g(a, :ts)} class="small muted sx-ts">{g(a, :ts)}</span>
        </div>
        <div class="sx-chips">
          <button :for={o <- options(a)} type="button" class={["sx-chip", chosen?(a, o) && "on"]}
            phx-click={if chosen?(a, o), do: "keep", else: "override"} phx-value-id={g(a, :id)} phx-value-option={g(o, :id)} phx-target={@myself}
            title={if chosen?(a, o), do: "Keep the assumed answer", else: "Switch to this answer"}>{g(o, :label) || g(o, :id)}</button>
          <button :if={free_text?(a)} type="button" class="sx-chip" phx-click="pop" phx-value-id={g(a, :id)} phx-target={@myself}>Something else…</button>
          <button type="button" class="btn ghost tiny sx-ok" phx-click="keep" phx-value-id={g(a, :id)} phx-target={@myself} title="That's fine: keep it as my answer" aria-label="Fine, keep it">✓</button>
        </div>
      </div>
    </div>
    """
  end

  attr :p, :map, required: true
  attr :myself, :any, required: true

  defp pop_dialog(assigns) do
    ~H"""
    <dialog class="cdlg sx-pop" id="sx-pop" open data-autoshow phx-hook="AutoModal"
      phx-window-keydown="unpop" phx-key="Escape" phx-target={@myself} aria-labelledby="sx-pop-h">
      <div class="cdlg-body">
        <div class="tiny muted">Assumed<span :if={@p["from"]}> by {@p["from"]}</span><span :if={g(@p, :ts)}> · {g(@p, :ts)}</span></div>
        <h2 id="sx-pop-h">{question(@p)}</h2>
        <div :if={g(fields(@p), :body) not in [nil, ""]} class="small md">{PoliankaWeb.SessionLive.Md.html(to_string(g(fields(@p), :body)))}</div>
        <p :if={g(fields(@p), :meanwhile) not in [nil, ""]} class="small muted">Meanwhile: {g(fields(@p), :meanwhile)}</p>
        <div class="sx-pop-opts qc-rows">
          <button :for={o <- options(@p)} type="button" class={["qc-row sx-opt", chosen?(@p, o) && "assumed recr"]}
            phx-click={if chosen?(@p, o), do: "keep", else: "override"} phx-value-id={g(@p, :id)} phx-value-option={g(o, :id)} phx-target={@myself}>
            <b>{g(o, :label) || g(o, :id)}</b><span :if={chosen?(@p, o)} class="rec">Assumed</span>
            <span :if={g(o, :consequence) not in [nil, ""]} class="cons sx-cons">{g(o, :consequence)}</span>
          </button>
        </div>
        <form :if={free_text?(@p)} class="row" phx-submit="override" phx-target={@myself}>
          <input type="hidden" name="lid" value={g(@p, :id)} />
          <input type="text" name="text" placeholder="Something else…" autocomplete="off" maxlength="300" aria-label="Your own answer" />
          <button class="btn sm primary">Answer</button>
        </form>
        <div class="cdlg-acts"><button type="button" class="btn ghost" data-dlg-close phx-click="unpop" phx-target={@myself}>Close</button></div>
      </div>
    </dialog>
    """
  end

  defp fields(a) do
    f = g(a, :fields)

    if is_binary(f),
      do:
        (case JSON.decode(f) do
           {:ok, %{} = m} -> m
           _ -> %{}
         end),
      else: f || %{}
  end

  defp options(a) do
    case g(fields(a), :options) do
      l when is_list(l) ->
        Enum.flat_map(l, fn o ->
          if is_map(o), do: [o], else: if(is_binary(o), do: [%{"id" => o, "label" => o}], else: [])
        end)

      _ ->
        []
    end
  end

  defp chosen?(a, o),
    do: to_string(g(o, :id)) in (a |> fields() |> g(:chosen) |> to_string() |> String.split(",", trim: true))

  # the question as asked; older entries only have "<labels> — <question>"
  defp question(a) do
    case g(fields(a), :question) do
      q when is_binary(q) and q != "" -> q
      _ -> a |> g(:text) |> to_string() |> String.split(" — ", parts: 2) |> List.last()
    end
  end

  # free text when the ask allowed it (or it had no options to pick from)
  defp free_text?(a), do: g(fields(a), :allow_free_text) in [true, "true"] or options(a) == []
end
