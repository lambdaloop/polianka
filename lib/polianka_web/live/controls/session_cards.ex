defmodule PoliankaWeb.Controls.SessionCards do
  @moduledoc """
  The session page's "decide" cards and card buttons (parity rows 94, 98, 99, 100). One per page, dom id `sx`:
  transcript cards elsewhere on the page send their buttons here with `phx-target="#sx"`.

    * assumptions made while Lili was away (ledger type `assumption`, active): one muted line in the chat
      ("assumed: …") with ✓ (fine: `Actions.keep_assumption`, recorded as Lili's answer, dismisses it) and Undo to
      another option or Other… with text → `Actions.override_assumption`.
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
  def mount(socket), do: {:ok, assign(socket, assumptions: [], intents: [], msg: nil, other: nil, done: MapSet.new())}

  @impl true
  def update(assigns, socket) do
    # parent re-renders (streaming) must not re-read the tables: load on first mount, a page change or a new `rev`
    key = {Map.get(assigns, :nid), Map.get(assigns, :tid), Map.get(assigns, :rev)}
    stale = Map.get(socket.assigns, :key) != key
    socket = assign(socket, key: key, nid: Map.get(assigns, :nid), tid: Map.get(assigns, :tid), root: Map.get(assigns, :root, false) == true)
    {:ok, if(stale, do: load(socket), else: socket)}
  end

  @doc false
  def load(socket) do
    %{tid: tid, nid: nid, root: root} = socket.assigns

    if is_binary(tid) do
      mine = fn r -> root or to_string(g(r, :node) || g(r, :session) || "") in [to_string(nid), ""] end

      sess =
        case Data.read(:table, [tid, "sessions"]) do
          {:ok, l} when is_list(l) -> Map.new(l, &{to_string(g(&1, :id)), &1})
          _ -> %{}
        end

      ass =
        case Data.read(:ledger, [tid, [status: "active"]]) do
          {:ok, l} when is_list(l) ->
            l
            |> Enum.filter(&(g(&1, :type) == "assumption" and assumption_here?(&1, nid, root, sess)))
            |> Enum.map(&Map.put(&1, "from", from_name(&1, nid, sess)))
          _ -> []
        end

      ints =
        case Data.read(:table, [tid, "intents"]) do
          {:ok, l} when is_list(l) -> Enum.filter(l, &(doubt?(&1) and mine.(&1)))
          _ -> []
        end

      assign(socket, assumptions: ass, intents: ints)
    else
      socket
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
    if owner in ["", to_string(nid)], do: nil, else: (s = sess[owner] || %{}; g(s, :name) || g(s, :title) || owner)
  end

  @doc "An intent Lili can settle: it ended without a known outcome and nobody gave a verdict."
  def doubt?(i), do: g(i, :outcome) in ["unknown", "aborted"] and g(i, :verdict) in [nil, ""]

  @doc "An answered ask Lili answered on the web (so she can take it back)."
  def withdrawable?(a) do
    ans = g(a, :answer)
    ans = if is_binary(ans), do: (case JSON.decode(ans) do {:ok, %{} = m} -> m; _ -> %{} end), else: ans || %{}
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
    do: act(assign(socket, other: nil), :override_assumption, [lid, [topic: socket.assigns.tid, text: t]], "as:" <> lid, "Overridden.")

  def handle_event("other", %{"id" => lid}, socket), do: {:noreply, assign(socket, other: lid)}

  def handle_event("intent", %{"id" => iid, "verdict" => v}, socket),
    do: act(socket, :resolve_intent, [iid, v, [topic: socket.assigns.tid]], "in:" <> iid, "Settled.")

  defp topic(p, socket), do: [topic: (p["topic"] not in [nil, ""] && p["topic"]) || socket.assigns.tid]

  defp act(socket, fun, args, key, _ok) do
    case Data.act(fun, args) do
      # success needs no text: the card leaves the list (a lingering "Kept." read like a session message)
      {:ok, _} -> {:noreply, socket |> assign(msg: nil, done: MapSet.put(socket.assigns.done, key)) |> load()}
      {:error, r} -> {:noreply, assign(socket, msg: "Not done (#{PoliankaWeb.Controls.Helpers.err_text(r)}).")}
      _ -> {:noreply, assign(socket, msg: "Not done.")}
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, ass: Enum.reject(assigns.assumptions, &MapSet.member?(assigns.done, "as:#{g(&1, :id)}")),
      ints: Enum.reject(assigns.intents, &MapSet.member?(assigns.done, "in:#{g(&1, :id)}")))

    ~H"""
    <div id="sx" class="sx">
      <div :if={@msg} class="sx-msg small muted" role="status">{@msg}</div>
      <div :for={a <- @ass} class="entry xcard status mnr sx-as" id={"sx-as-#{g(a, :id)}"}>
        <details class="sx-as-d" id={"sx-as-d-#{g(a, :id)}"} open={@other == to_string(g(a, :id))}>
          <summary class="muted">assumed: {g(a, :text)}<span :if={a["from"]} class="sx-from"> · from {a["from"]}</span></summary>
          <dl class="sx-as-body small">
            <dt>Chose</dt><dd>{chosen_labels(a)}</dd>
            <dt :if={g(fields(a), :meanwhile) not in [nil, ""]}>Meanwhile</dt><dd :if={g(fields(a), :meanwhile) not in [nil, ""]}>{g(fields(a), :meanwhile)}</dd>
            <dt :if={g(a, :ts)}>When</dt><dd :if={g(a, :ts)}>{g(a, :ts)}</dd>
          </dl>
          <div :if={@other != to_string(g(a, :id))} class="sx-as-acts">
            <span class="small muted">Use instead:</span>
            <button :for={o <- undo_options(a)} type="button" class="btn ghost tiny" phx-click="override" phx-value-id={g(a, :id)} phx-value-option={g(o, :id)} phx-target={@myself} title="Use this instead">↶ {g(o, :label) || g(o, :id)}</button>
            <button type="button" class="btn ghost tiny" phx-click="other" phx-value-id={g(a, :id)} phx-target={@myself}>{if undo_options(a) == [], do: "Undo…", else: "Other…"}</button>
          </div>
          <form :if={@other == to_string(g(a, :id))} class="row" phx-submit="override" phx-target={@myself}>
            <input type="hidden" name="lid" value={g(a, :id)} />
            <input type="text" name="text" placeholder="What should it be instead?" autocomplete="off" maxlength="300" />
            <button class="btn sm primary">Override</button>
          </form>
        </details>
        <button type="button" class="btn ghost tiny sx-ok" phx-click="keep" phx-value-id={g(a, :id)} phx-target={@myself} title="That's fine: keep it as my answer" aria-label="Fine, keep it">✓</button>
      </div>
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

  defp chosen_labels(a) do
    chosen = a |> fields() |> g(:chosen) |> to_string() |> String.split(",", trim: true)
    os = options(a)
    Enum.map_join(chosen, ", ", fn id -> Enum.find_value(os, id, &(to_string(g(&1, :id)) == id && (g(&1, :label) || id))) end)
  end

  # the options Lili can switch to: everything but what was assumed
  defp undo_options(a) do
    chosen = a |> fields() |> g(:chosen) |> to_string() |> String.split(",", trim: true)
    Enum.reject(options(a), &(to_string(g(&1, :id)) in chosen))
  end

  defp fields(a) do
    f = g(a, :fields)
    if is_binary(f), do: (case JSON.decode(f) do {:ok, %{} = m} -> m; _ -> %{} end), else: f || %{}
  end

  defp options(a) do
    f = g(a, :fields)
    f = if is_binary(f), do: (case JSON.decode(f) do {:ok, %{} = m} -> m; _ -> %{} end), else: f || %{}
    case g(f, :options) do
      l when is_list(l) -> Enum.filter(l, &is_map/1)
      _ -> []
    end
  end
end
