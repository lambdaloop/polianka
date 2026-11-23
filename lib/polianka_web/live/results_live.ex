defmodule PoliankaWeb.ResultsLive do
  @moduledoc "/t/:tid/results : results by tab, Reject with a reason (port of results.html)."
  use Phoenix.LiveView
  import PoliankaWeb.HomeLive.Pages, only: [g: 2, ago: 1]
  alias PoliankaWeb.HomeLive.Pages

  @tabs [{"review", "Needs review"}, {"all", "All"}, {"rejected", "Rejected"}, {"superseded", "Superseded"}]

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)

    {:ok,
     socket
     |> assign(tid: tid, tab: tab(Pages.param(params, session, "tab")), load_error: nil, rejecting: nil, flash_msg: nil, page_title: "Results")
     |> load()}
  end

  defp tab(t) do
    if t in Enum.map(@tabs, &elem(&1, 0)), do: t, else: "review"
  end

  defp load(socket), do: Pages.assign_read(socket, :results, :results, [socket.assigns.tid], [])

  def visible(rows, "all"), do: rows
  def visible(rows, "review"), do: Enum.filter(rows, &(g(&1, :status) in ["proposed", "new", "review", "pending", "needs_review", nil]))
  def visible(rows, tab), do: Enum.filter(rows, &(g(&1, :status) == tab))

  @impl true
  def handle_event("reject_open", %{"rid" => rid}, socket), do: {:noreply, assign(socket, :rejecting, rid)}
  def handle_event("reject_cancel", _, socket), do: {:noreply, assign(socket, :rejecting, nil)}

  def handle_event("reject", %{"rid" => rid} = p, socket) do
    reason = String.trim(p["reason"] || "")

    msg =
      case Pages.action(:reject_result, [rid, reason, [topic: socket.assigns.tid, idem: Pages.idem()]]) do
        {:ok, _} -> "Rejected."
        {:error, why} -> "Reject failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(rejecting: nil, flash_msg: msg) |> load()}
  end

  def handle_event(ev, %{"rid" => rid}, socket) when ev in ~w(accept request_review unreview) do
    o = [topic: socket.assigns.tid, idem: Pages.idem()]

    {fun, args, ok} =
      case ev do
        "accept" -> {:accept_result, [rid, o], "Accepted."}
        "request_review" -> {:request_review, [rid, o], "Review requested."}
        "unreview" -> {:review_result, [rid, "unreview", o], "Review cleared."}
      end

    msg =
      case Pages.action(fun, args) do
        {:ok, _} -> ok
        {:error, why} -> "Failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(flash_msg: msg) |> load()}
  end

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :tabs, @tabs)

    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]} cur_topic={assigns[:cur_topic] || assigns[:tid]}>
    <div id="results">
      <div class="crumbs"><a href={"/t/#{@tid}"}>topic</a> › results</div>
      <h2>Results</h2>
      <nav class="row">
        <a :for={{k, l} <- @tabs} class={["btn", @tab == k && "primary"]} href={"?tab=#{k}"}>{l}</a>
        <a class="btn" href={"/t/#{@tid}/media"}>Artifacts</a>
      </nav>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <div :for={r <- visible(@results, @tab)} class="tree-row" id={"r-#{g(r, :id)}"}>
        <span class="chip">{g(r, :status)}</span>{if g(r, :key), do: "★"}
        <a href={"/r/#{g(r, :id)}"}><span class="name">{g(r, :claim)}</span></a>
        <span class="detail">{g(r, :node_name)} · {ago(g(r, :created_at))}</span>
        <button :if={g(r, :status) != "rejected" and @rejecting != g(r, :id)} class="btn" phx-click="reject_open" phx-value-rid={g(r, :id)}>Reject</button>
        <button :if={g(r, :status) not in ["accepted", "rejected", "superseded"]} class="btn" phx-click="accept" phx-value-rid={g(r, :id)} id={"accept-#{g(r, :id)}"}>Accept</button>
        <button class="btn" phx-click="request_review" phx-value-rid={g(r, :id)} id={"rreview-#{g(r, :id)}"}>Request review</button>
        <button :if={g(r, :status) in ["accepted", "rejected"]} class="btn" phx-click="unreview" phx-value-rid={g(r, :id)} id={"unreview-#{g(r, :id)}"}>Undo review</button>
        <form :if={@rejecting == g(r, :id)} phx-submit="reject" class="row" id={"reject-#{g(r, :id)}"}>
          <input type="hidden" name="rid" value={g(r, :id)} />
          <input type="text" name="reason" placeholder="Why? (the session reads this)" />
          <button class="btn primary">Reject</button>
          <button type="button" class="btn" phx-click="reject_cancel">Cancel</button>
        </form>
      </div>
      <p :if={visible(@results, @tab) == []} class="muted">Nothing here.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
