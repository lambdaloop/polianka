defmodule PoliankaWeb.LedgerLive do
  @moduledoc "/t/:tid/ledger : notes card, proposals with Confirm (port of ledger.html/_ledger_row.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic, :tid]}
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @groups [
    {"policy", "Policies"},
    {"agreement", "Agreements"},
    {"decision", "Decisions"},
    {"fact", "Facts"},
    {:other, "Other"}
  ]

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, load_error: nil, flash_msg: nil, editing: nil, page_title: "Notes") |> load()}
  end

  defp load(socket), do: Pages.assign_read(socket, :entries, :ledger, [socket.assigns.tid], [])

  def proposed(es), do: Enum.filter(es, &(g(&1, :status) == "proposed"))

  def group(es, :other) do
    known = for {t, _} <- @groups, is_binary(t), do: t
    Enum.filter(es, &(g(&1, :status) != "proposed" and g(&1, :type) not in known))
  end

  def group(es, type), do: Enum.filter(es, &(g(&1, :status) != "proposed" and g(&1, :type) == type))

  @impl true
  def handle_event("confirm", %{"eid" => eid}, socket) do
    msg =
      case Pages.action(:confirm_ledger, [eid, [topic: socket.assigns.tid, idem_key: Pages.idem_key()]]) do
        {:ok, _} -> "Confirmed."
        {:error, why} -> "Confirm failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  def handle_event("add", p, socket), do: {:noreply, socket |> assign(:flash_msg, add(p, socket.assigns.tid)) |> load()}

  def handle_event("supersede_open", %{"eid" => eid}, socket), do: {:noreply, assign(socket, :editing, eid)}
  def handle_event("supersede_cancel", _, socket), do: {:noreply, assign(socket, :editing, nil)}

  def handle_event("supersede", %{"eid" => eid} = p, socket) do
    text = String.trim(p["text"] || "")

    msg =
      if text == "",
        do: "Write the replacement first.",
        else:
          res(
            Pages.action(:supersede_ledger, [eid, text, [topic: socket.assigns.tid, idem_key: Pages.idem_key()]]),
            "Replaced."
          )

    {:noreply, socket |> assign(flash_msg: msg, editing: nil) |> load()}
  end

  def handle_event("status", %{"eid" => eid, "op" => op}, socket) when op in ~w(pin unpin reject revert) do
    msg =
      res(
        Pages.action(:ledger_status, [eid, op, [topic: socket.assigns.tid, idem_key: Pages.idem_key()]]),
        "Done: #{op}."
      )

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  defp add(p, tid) do
    case String.trim(p["text"] || "") do
      "" ->
        "Write the note first."

      text ->
        o = [topic: tid, idem_key: Pages.idem_key(), type: p["type"] || "fact"]
        o = if (b = String.trim(p["body"] || "")) != "", do: [{:body, b} | o], else: o
        res(Pages.action(:add_ledger, [tid, text, o]), "Added.")
    end
  end

  defp res({:ok, _}, ok), do: ok
  defp res({:error, why}, _), do: "Failed: " <> Pages.format_err(why)

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  attr :e, :map, required: true
  attr :editing, :any, default: nil

  def row(assigns) do
    ~H"""
    <div class="ledger-row" id={"le-#{g(@e, :id)}"}>
      <span :if={g(@e, :prefix)} class="chip">{g(@e, :prefix)}</span>
      <span class="lr-text">{g(@e, :text)}</span>
      <span class="meta lr-meta">
        <span>{String.replace(to_string(g(@e, :type)), "_", " ")}</span>
        <span :if={g(@e, :status) not in ["active", nil]} class="chip warn">{g(@e, :status)}</span>
        <span>by {if g(@e, :by_kind) == "human", do: "you", else: g(@e, :by_kind) || "?"}</span>
        <span class="mono tiny" title="ledger id">{g(@e, :id)}</span>
      </span>
      <span :if={g(@e, :status) != "proposed"} class="lr-acts">
        <button :if={!g(@e, :pinned)} class="btn sm" phx-click="status" phx-value-op="pin" phx-value-eid={g(@e, :id)} id={"pin-#{g(@e, :id)}"}>Pin</button>
        <button :if={g(@e, :pinned)} class="btn sm" phx-click="status" phx-value-op="unpin" phx-value-eid={g(@e, :id)} id={"unpin-#{g(@e, :id)}"}>Unpin</button>
        <button :if={@editing != g(@e, :id)} class="btn sm" phx-click="supersede_open" phx-value-eid={g(@e, :id)} id={"edit-#{g(@e, :id)}"}>Edit</button>
      </span>
      <form :if={@editing == g(@e, :id)} phx-submit="supersede" class="row" id={"supersede-#{g(@e, :id)}"}>
        <input type="hidden" name="eid" value={g(@e, :id)} />
        <input type="text" name="text" value={g(@e, :text)} />
        <button class="btn primary">Save</button>
        <button type="button" class="btn" phx-click="supersede_cancel">Cancel</button>
      </form>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :groups, @groups)

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div id="ledger">
      <div class="page-head"><div><h1>Notes</h1>
        <div class="sub">The facts, agreements and rules your sessions work by. Sessions re-read this card; edit it and they follow.</div></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <div id="ledger-body">
        <div :if={proposed(@entries) != []} class="banner">
          {length(proposed(@entries))} proposal{if length(proposed(@entries)) > 1, do: "s"}
          <div :for={e <- proposed(@entries)} class="card">
            <.row e={e} />
            <button class="btn primary" phx-click="confirm" phx-value-eid={g(e, :id)} id={"confirm-#{g(e, :id)}"}>Confirm</button>
            <button class="btn" phx-click="status" phx-value-op="reject" phx-value-eid={g(e, :id)} id={"lreject-#{g(e, :id)}"}>Reject</button>
          </div>
        </div>
        <%= for {type, label} <- @groups, es = group(@entries, type), es != [] do %>
          <h3>{label}</h3>
          <.row :for={e <- es} e={e} editing={@editing} />
        <% end %>
        <div :if={@entries == []} class="empty muted">No notes yet.</div>
        <form phx-submit="add" id="ledger-add" class="card">
          <select name="type"><option value="fact">Fact</option><option value="agreement">Agreement</option><option value="decision">Decision</option><option value="policy">Policy</option></select>
          <input type="text" name="text" placeholder="Add a note your sessions should follow" />
          <textarea name="body" placeholder="Details (optional)"></textarea>
          <button class="btn primary">Add</button>
        </form>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
