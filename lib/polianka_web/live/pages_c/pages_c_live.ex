defmodule PoliankaWeb.SubagentsLive do
  @moduledoc "/t/:tid/subagents: sub-agents, background tasks and swarms of a topic, live first (row 28)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.Read.PagesC

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, page_title: "Sub-agents") |> load()}
  end

  defp load(socket) do
    case PagesC.subagents(socket.assigns.tid) do
      {:ok, %{topic: t, rows: rows}} -> assign(socket, topic: t, rows: rows, load_error: nil)
      e -> assign(socket, topic: %{}, rows: [], load_error: "could not load: #{inspect(e)}")
    end
  end

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :counts, PagesC.sub_counts(assigns.rows))

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page" id="subagents-page">
      <div class="page-head">
        <h1>Sub-agents</h1>
        <div class="sub"><a href={"/t/#{@tid}/overview"}>{Pages.topic_title(@topic, @tid)}</a> ·
          <span id="sub-counts">{@counts.live} live · {@counts.failed} failed · {@counts.total} total</span></div>
      </div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@rows == []} class="sub" id="subs-empty">No sub-agents yet.</p>
      <table :if={@rows != []} class="tbl" id="subs">
        <tr><th>Kind</th><th>Task</th><th>Session</th><th>Status</th><th>Started</th><th>Last activity</th></tr>
        <tr :for={r <- @rows} id={"sub-#{g(r, :id)}"} class={if r["live"], do: "live"}>
          <td>{g(r, :kind)}</td><td><a href={"/n/#{g(r, :node)}/sub/#{g(r, :id)}"}>{g(r, :description) || g(r, :title) || g(r, :id)}</a></td>
          <td><a href={"/n/#{g(r, :node)}"}>{r["node_name"]}</a></td>
          <td>{if r["live"], do: "live", else: g(r, :status)}</td>
          <td>{Pages.ago(g(r, :started_at))}</td><td>{Pages.ago(g(r, :last_activity_at))}</td>
        </tr>
      </table>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end

defmodule PoliankaWeb.AdminLive do
  @moduledoc "/admin: workstations, pairings, users, store backup (row 34, TS ops.py admin_app)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.Actions.PagesC, as: Act
  alias PoliankaWeb.Read.PagesC

  @impl true
  def mount(_params, _session, socket),
    do: {:ok, socket |> assign(page_title: "Admin", flash_msg: nil) |> load()}

  defp load(socket), do: assign(socket, :admin, PagesC.admin())

  defp done(socket, res, ok_msg) do
    msg =
      case res do
        {:ok, v} -> ok_msg.(v)
        :ok -> ok_msg.(nil)
        {:error, e} -> "failed: #{inspect(e)}"
        e -> "failed: #{inspect(e)}"
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  @impl true
  def handle_event("add_host", %{"alias" => a}, socket) when a != "",
    do: done(socket, Act.run(:add_host, [String.trim(a)]), fn _ -> "added #{a}" end)

  def handle_event("add_host", _, socket), do: {:noreply, assign(socket, :flash_msg, "alias required")}

  def handle_event("revoke_host", %{"alias" => a}, socket),
    do: done(socket, Act.run(:revoke_host, [a]), fn _ -> "revoked #{a}" end)

  def handle_event("pair", %{"code" => c, "ok" => ok}, socket),
    do:
      done(socket, Act.run(:decide_pair, [c, ok == "1"]), fn _ ->
        if ok == "1", do: "approved #{c}", else: "rejected #{c}"
      end)

  def handle_event("backup", _, socket),
    do: done(socket, Act.run(:backup, []), fn v -> "backup done #{if is_binary(v), do: v, else: ""}" end)

  def handle_event("revoke_sessions", _, socket),
    do: done(socket, Act.run(:revoke_sessions, [socket.assigns.admin.users]), fn n -> "signed out #{n} sessions" end)

  def handle_event("reload_users", _, socket),
    do: done(socket, Act.run(:reload_users, []), fn n -> "#{n} users" end)

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic}>
    <div class="topic-page" id="admin-page">
      <div class="page-head"><h1>Admin</h1><div class="sub">hub operations</div></div>
      <p :if={@flash_msg} class="banner small" id="admin-msg">{@flash_msg}</p>
      <h3>Workstations</h3>
      <table class="tbl" id="hosts">
        <tr><th>Alias</th><th>Status</th><th>Last seen</th><th></th></tr>
        <tr :for={h <- @admin.hosts}>
          <td>{g(h, :alias)}</td><td>{g(h, :status)}</td><td>{PoliankaWeb.HomeLive.Pages.ago(g(h, :last_seen))}</td>
          <td><button id={"revoke-#{g(h, :alias)}"} phx-click="revoke_host" phx-value-alias={g(h, :alias)} data-confirm="Revoke this workstation?">revoke</button></td>
        </tr>
      </table>
      <form id="add-host" phx-submit="add_host"><input name="alias" placeholder="alias"/><button>Add workstation</button></form>
      <h3>Pending pairings</h3>
      <p :if={@admin.pairings == []} class="sub">none</p>
      <table :if={@admin.pairings != []} class="tbl" id="pairings">
        <tr :for={p <- @admin.pairings}>
          <td>{g(p, :code)}</td><td>{g(p, :alias) || g(p, :host)}</td>
          <td><button id={"approve-#{g(p, :code)}"} phx-click="pair" phx-value-code={g(p, :code)} phx-value-ok="1">approve</button>
            <button id={"reject-#{g(p, :code)}"} phx-click="pair" phx-value-code={g(p, :code)} phx-value-ok="0">reject</button></td>
        </tr>
      </table>
      <h3>Users</h3>
      <p id="users">{Enum.join(@admin.users, ", ")}</p>
      <button id="reload-users" phx-click="reload_users">Reload users</button>
      <button id="revoke-sessions" phx-click="revoke_sessions" data-confirm="Sign out every web session?">Sign out all sessions</button>
      <h3>Store</h3>
      <table class="tbl" id="store"><tr :for={{k, v} <- Enum.sort(Map.to_list(@admin.store))}><td>{k}</td><td>{inspect(v)}</td></tr></table>
      <button id="backup" phx-click="backup">Backup now</button>
      <p class="sub small">Global hold, setup codes, passwords and rebuild are not ported (see docs/parity-checklist.md).</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end

defmodule PoliankaWeb.PromptsLive do
  @moduledoc "/prompts: system-prompt versions in use, grouped by template hash (row 37, prompts part)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.Read.PagesC

  @impl true
  def mount(params, session, socket) do
    h = PoliankaWeb.HomeLive.Pages.param(params, session, "hash")

    {list, err} =
      case PagesC.prompts() do
        {:ok, l} -> {l, nil}
        e -> {[], "could not load: #{inspect(e)}"}
      end

    list = if h, do: Enum.filter(list, &String.starts_with?(&1.hash, h)), else: list
    {:ok, assign(socket, page_title: "Prompts", list: list, hash: h, load_error: err)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic}>
    <div class="topic-page" id="prompts-page">
      <div class="page-head"><h1>Prompt versions</h1><div class="sub">{length(@list)} versions</div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@hash && @list == []} id="not-found">not found</p>
      <div :for={p <- @list} class="card" id={"prompt-#{PagesC.short(p.hash)}"}>
        <h3><a href={"/prompts/#{p.hash}"}>{p.label}</a> <span class="sub">{PagesC.short(p.hash)}</span></h3>
        <div class="sub">{length(p.sessions)} sessions · last {PoliankaWeb.HomeLive.Pages.ago(p.last_seen)}</div>
        <ul :if={p.layers != []}><li :for={l <- p.layers}>{l["id"] || l["name"]} <span class="sub">{l["hash"]}</span></li></ul>
        <div :if={@hash}><a :for={s <- p.sessions} href={"/n/#{g(s, :id)}"}>{g(s, :name) || g(s, :id)} </a></div>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end

defmodule PoliankaWeb.DigestLive do
  @moduledoc "/t/:tid/digest: \"while you were away\" topic head digest (row 56, TS digest.py; no LLM)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.Read.PagesC

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")

    since =
      case Pages.param(params, session, "since") do
        nil ->
          nil

        s ->
          case Integer.parse(to_string(s)) do
            {n, _} -> n
            _ -> nil
          end
      end

    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, user: session["user"], since: since, page_title: "Digest") |> load()}
  end

  defp load(s) do
    case PagesC.digest(s.assigns.tid, s.assigns.user, s.assigns.since) do
      {:ok, d} -> assign(s, d: d, load_error: nil)
      e -> assign(s, d: PagesC.build([], %{}, s.assigns.since), load_error: "could not load: #{inspect(e)}")
    end
  end

  @impl true
  def handle_event("mark_seen", _, s) do
    PagesC.mark_seen(s.assigns.user, s.assigns.tid, s.assigns.d.max_rowid)
    {:noreply, s |> assign(:since, s.assigns.d.max_rowid) |> load()}
  end

  @impl true
  def handle_info({:events, _}, s), do: {:noreply, load(s)}
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page" id="digest-page">
      <div class="page-head">
        <h1>While you were away</h1>
        <div class="sub" id="digest-counts"><a href={"/t/#{@tid}/overview"}>topic</a> ·
          {@d.counts.results} results ({@d.counts.key} key) · {@d.counts.open} open asks · {@d.counts.watch_fail} watch failures</div>
      </div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={Map.get(@d, :truncated)} class="banner small" id="digest-truncated">
        More events than fit arrived: only the newest are summarised, older unseen ones are not listed.
      </p>
      <p :if={@d.behavior == [] and @d.infra == []} id="digest-empty" class="sub">Nothing new.</p>
      <ul class="digest" id="digest-lines">
        <li :for={l <- @d.behavior} class={"g-" <> l["group"]}><span class="sub">{l["node_name"] || l["node"]}</span> {l["text"]}</li>
      </ul>
      <details :if={@d.infra != []} id="digest-infra"><summary>infra ({length(@d.infra)})</summary>
        <ul><li :for={l <- @d.infra}>{l["text"]}</li></ul></details>
      <p :if={@d.more > 0} class="sub" id="digest-more">+{@d.more} more</p>
      <p :if={@d.missing_takeaway > 0} class="sub small">{@d.missing_takeaway} events without takeaway</p>
      <button id="mark-seen" phx-click="mark_seen">Mark read</button>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
