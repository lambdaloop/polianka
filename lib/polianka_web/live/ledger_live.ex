defmodule PoliankaWeb.LedgerLive do
  @moduledoc "/t/:tid/ledger : notes card, proposals with Confirm (port of ledger.html/_ledger_row.html)."
  use Phoenix.LiveView
  import PoliankaWeb.HomeLive.Pages, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @groups [{"policy", "Policies"}, {"agreement", "Agreements"}, {"decision", "Decisions"}, {"fact", "Facts"}, {:other, "Other"}]

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, load_error: nil, flash_msg: nil, page_title: "Notes") |> load()}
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
      case Pages.action(:confirm_ledger, [eid, [topic: socket.assigns.tid, idem: Pages.idem()]]) do
        {:ok, _} -> "Confirmed."
        {:error, why} -> "Confirm failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  attr :e, :map, required: true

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
    </div>
    """
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :groups, @groups)

    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]} cur_topic={assigns[:cur_topic] || assigns[:tid]}>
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
          </div>
        </div>
        <%= for {type, label} <- @groups, es = group(@entries, type), es != [] do %>
          <h3>{label}</h3>
          <.row :for={e <- es} e={e} />
        <% end %>
        <div :if={@entries == []} class="empty muted">No notes yet.</div>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
