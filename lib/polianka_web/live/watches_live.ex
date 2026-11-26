defmodule PoliankaWeb.WatchesLive do
  @moduledoc "/t/:tid/watches : jobs being watched, Check now (port of watches.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic, :tid]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, load_error: nil, flash_msg: nil, page_title: "Jobs") |> load()}
  end

  defp load(socket) do
    s = Pages.assign_read(socket, :watches, :watches, [socket.assigns.tid], [])
    assign(s, watches: PoliankaWeb.Read.Jobs.watches(s.assigns.watches || []), names: names(socket.assigns.tid))
  end

  # session id -> name, for the owner line (a failed read leaves the ids)
  defp names(tid) do
    case Pages.read(:topic, [tid, [slim: true]]) do
      {:ok, %{sessions: ss}} -> Map.new(ss, &{&1["id"], &1["name"]})
      _ -> %{}
    end
  end

  defp owner(w, names) do
    id = g(w, :owner)
    g(w, :owner_name) || names[id] || id
  end

  @impl true
  def handle_event("check", %{"wid" => wid}, socket) do
    msg =
      case Pages.action(:check_watch, [wid, [topic: socket.assigns.tid, idem_key: Pages.idem_key()]]) do
        {:ok, _} -> "Check requested."
        {:error, why} -> "Check failed: " <> Pages.format_err(why)
      end

    {:noreply, assign(socket, :flash_msg, msg)}
  end

  def handle_event("remove", %{"wid" => wid}, socket) do
    msg =
      case Pages.action(:remove_watch, [wid, [topic: socket.assigns.tid, idem_key: Pages.idem_key()]]) do
        {:ok, _} -> "Stopped watching."
        {:error, why} -> "Remove failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  def handle_event("edit", %{"wid" => wid} = p, socket) do
    patch = for k <- ~w(every timeout max_runtime), (v = String.trim(p[k] || "")) != "", into: %{}, do: {k, v}

    msg =
      if patch == %{} do
        "Nothing to change."
      else
        case Pages.action(:edit_watch, [wid, patch, [topic: socket.assigns.tid, idem_key: Pages.idem_key()]]) do
          {:ok, _} -> "Saved."
          {:error, why} -> "Edit failed: " <> Pages.format_err(why)
        end
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  defp cls(w), do: if(g(w, :alert), do: "now", else: if(g(w, :state) == "armed", do: "soon", else: "fyi"))

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div id="watches">
      <div class="page-head"><div><h1>Jobs</h1>
        <div class="sub">Cluster jobs and long-running processes your sessions are keeping an eye on.</div></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <div id="watch-body">
        <div :for={w <- @watches} class={"card #{cls(w)}"} id={"w-#{g(w, :id)}"}>
          <div>
            <strong>{g(w, :name)}</strong>
            <span class={["chip", g(w, :alert) && "hold"]}>{g(w, :badge_word) || g(w, :state)}</span>
            <span class="small muted">{g(w, :title)} · owner <a :if={g(w, :owner)} href={"/n/#{g(w, :owner)}"}>{owner(w, @names)}</a></span>
          </div>
          <div :if={g(w, :pct)} class="small"><progress max="100" value={g(w, :pct)}></progress> {round(g(w, :pct))}%</div>
          <div :if={g(g(g(w, :alerts), :scope), :note)} class="small muted" id={"w-scope-#{g(w, :id)}"}>{g(g(g(w, :alerts), :scope), :note)}</div>
          <div class="small muted">last check {ago(g(w, :last_check_at))}<span :if={g(w, :next_check_at)}> · next {PoliankaWeb.Read.Jobs.fmt_when(g(w, :next_check_at), PoliankaWeb.Read.Jobs.now_s())}</span></div>
          <details :if={g(w, :last_digest)}><summary class="small">{String.slice(hd(String.split(g(w, :last_digest), "\n")), 0, 120)}</summary><pre>{g(w, :last_digest)}</pre></details>
          <button class="btn" phx-click="check" phx-value-wid={g(w, :id)} id={"check-#{g(w, :id)}"}>Check now</button>
          <button class="btn" phx-click="remove" phx-value-wid={g(w, :id)} id={"remove-#{g(w, :id)}"} data-confirm="Stop watching this job?">Stop watching</button>
          <details><summary class="small">Edit</summary>
            <form phx-submit="edit" id={"wedit-#{g(w, :id)}"} class="row">
              <input type="hidden" name="wid" value={g(w, :id)} />
              <input type="text" name="every" placeholder={"every (#{g(w, :every) || "e.g. 10m"})"} />
              <input type="text" name="timeout" placeholder="timeout" />
              <input type="text" name="max_runtime" placeholder="max runtime" />
              <button class="btn primary">Save</button>
            </form>
          </details>
        </div>
        <p :if={@watches == []} class="muted">No jobs are being watched.</p>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
