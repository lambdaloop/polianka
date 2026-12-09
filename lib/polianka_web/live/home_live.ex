defmodule PoliankaWeb.HomeLive do
  @moduledoc """
  / : the landing page (port of home.html/_home_main.html): a status title ("N running" / "All clear"),
  Needs you and Running rows, then the topic -> session tree. Built from the sidebar model
  (`PoliankaWeb.Sidebar`), which its on_mount keeps fresh.
  """
  use Phoenix.LiveView
  alias PoliankaWeb.{Layouts, Sidebar}
  alias PoliankaWeb.Components.Jobs, as: JC
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.Read.Jobs

  @impl true
  def mount(_params, _session, socket) do
    socket = socket |> assign(:page_title, "polianka") |> assign(:load_error, nil) |> assign(:new_topic_msg, nil)

    socket =
      if Map.has_key?(socket.assigns, :side) do
        socket
      else
        if connected?(socket), do: Sidebar.subscribe()
        assign(socket, :side, Sidebar.load())
      end

    {:ok, socket |> assign_new(:cur_topic, fn -> nil end) |> assign_new(:show_done, fn -> false end) |> derive()}
  end

  defp derive(socket) do
    side = Enum.map(socket.assigns.side || [], &with_jobs/1)
    all = Enum.flat_map(side, &Sidebar.flatten(&1.kids))

    need_sess =
      for t <- side,
          s <- Sidebar.flatten(t.kids),
          s.status == "needs_you",
          do: %{id: s.id, href: s.href, label: "Question", text: s.now, who: s.name, topic: t.name, at: s.at}

    running =
      for t <- side, r <- t.running do
        %{r | topic: if(r.level == 1, do: "manager", else: t.name)}
      end
      |> Enum.sort_by(&to_string(&1.at), :desc)

    assign(socket,
      starting: starting(side),
      tree: side,
      needs: need_sess,
      running: running,
      n_done: Enum.count(all, & &1.done)
    )
  end

  # Never say "no topics" while the node is still warming topic servers or the store holds
  # topics the page could not load yet: true, or a "done/total" progress string.
  @doc false
  def starting([_ | _]), do: false

  def starting(_) do
    case Polianka.Topic.Warmer.state() do
      %{finished_at: nil, done: d, total: t} when is_integer(t) -> "#{d}/#{t}"
      %{finished_at: nil} -> true
      _ -> Polianka.Config.get(:warm_topics) and uptime_ms() < 120_000
    end
  end

  defp uptime_ms, do: elem(:erlang.statistics(:wall_clock), 0)

  # The ⧗ jobs badges (watches + sub-agents + swarm workers + bg tasks, PoliankaWeb.Read.Jobs) on every session node
  # and an aggregate on the topic. Skipped when the sidebar model already carries them (`jb`).
  defp with_jobs(%{kind: "topic", id: tid} = t) do
    if Enum.any?(Sidebar.flatten(t.kids), &Map.has_key?(&1, :jb)) do
      t
    else
      b = Jobs.load(tid)
      put = fn n -> Map.put(n, :jb, b[to_string(n.id)]) end
      kids = deep(t.kids, put)
      running = Enum.map(t.running, put)
      mine = b[to_string(t.manager)]
      Map.merge(t, %{kids: kids, running: running, jb: topic_badge(b), mgr_jb: mine})
    end
  end

  defp with_jobs(t), do: t

  defp deep(ns, f), do: Enum.map(ns, fn n -> f.(%{n | kids: deep(n.kids, f)}) end)

  defp topic_badge(b) when map_size(b) == 0, do: nil

  defp topic_badge(b) do
    n = b |> Map.values() |> Enum.map(& &1.n) |> Enum.sum()
    head = "#{n} job#{if n == 1, do: "", else: "s"} running in this topic"
    %{n: n, text: "⧗", head: head, tip: Enum.join([head | Enum.map(Map.values(b), & &1.head)], "\n")}
  end

  @impl true
  def handle_info(msg, socket) when msg in [:side_reload, {:topics_changed}] do
    # Sidebar's on_mount hook (when present) already refreshed :side before :side_reload gets here.
    socket = if socket.assigns[:side_hooked], do: socket, else: assign(socket, :side, Sidebar.load())
    {:noreply, derive(socket)}
  end

  # no Sidebar hook on this socket: reload on a fold of a table the sidebar model reads
  def handle_info({:table_folded, _tid, _seq, tables, _keys}, socket) do
    if not socket.assigns[:side_hooked] and Sidebar.reload_on?(tables),
      do: handle_info(:side_reload, socket),
      else: {:noreply, socket}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  # Native topic (spec §7): the manager runs on this node's edge (or :test_home_topic_edge).
  @impl true
  def handle_event("home_done", %{"on" => on}, socket), do: {:noreply, assign(socket, :show_done, on == true)}

  def handle_event("new_topic", %{"name" => name}, socket) do
    name = String.trim(name || "")
    host = Polianka.Config.get(:test_home_topic_edge) || Polianka.CLI.default_edge()
    create = Polianka.Config.get(:test_home_topic_create)

    msg =
      cond do
        name == "" ->
          "Name required"

        true ->
          case (try do
                  create.(name, host: host)
                catch
                  k, e -> {:error, {k, e}}
                end) do
            {:ok, %{topic: t}} -> "Created #{t} on #{host}"
            {:error, e} -> "Could not create topic: #{inspect(e)}"
          end
      end

    {:noreply, assign(socket, :new_topic_msg, msg)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app side={@side} mainclass="home-main">
      <div id="home-main" class="home">
        <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
        <.title needs={@needs} running={@running} />
        <.needs :if={@needs != []} needs={@needs} />
        <.running :if={@running != []} running={@running} />
        <section class="ht-sec" id="topics" aria-label="Topics and sessions">
          <div class="ht-h">Topics<button :if={@n_done > 0} type="button" class="ht-donebtn" data-done-all aria-pressed="false">show completed ({@n_done})</button></div>
          <div :if={@tree == [] and @starting} class="ht-empty" id="topics-starting">Starting up: loading topics{if @starting != true, do: " (#{@starting})"}…</div>
          <div :if={@tree == [] and !@starting} class="ht-empty">No topics yet. Start <code>pi</code> in a folder with polianka enabled and it shows up here.</div>
          <div id="home-tree" class="ht-tree" role="tree" aria-label="Topics and sessions" phx-hook="HomeTree">
            <.hnode :for={t <- @tree} n={t} show_done={@show_done} />
          </div>
        </section>
        <section class="ht-sec" id="new-topic" aria-label="New topic">
          <div class="ht-h">New topic</div>
          <form id="new-topic-form" phx-submit="new_topic" class="ht-new">
            <input type="text" name="name" placeholder="Topic name" required autocomplete="off" />
            <button type="submit">Create</button>
          </form>
          <p :if={@new_topic_msg} class="small" id="new-topic-msg">{@new_topic_msg}</p>
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :needs, :list, required: true
  attr :running, :list, required: true

  defp title(assigns) do
    ~H"""
    <h1 class="ht-title">
      <%= if @needs != [] or @running != [] do %>
        <span :if={@needs != []} class="t-need">{length(@needs)} {if length(@needs) == 1, do: "needs you", else: "need you"}</span><span :if={@needs != [] and @running != []}> · </span><span :if={@running != []} class="t-run">{length(@running)} running</span>
      <% else %>
        All clear
      <% end %>
    </h1>
    """
  end

  attr :needs, :list, required: true

  defp needs(assigns) do
    ~H"""
    <section class="ht-sec" id="needs-you" aria-label="Waiting for you">
      <div class="ht-h">Needs you <span class="count">{length(@needs)}</span></div>
      <div class="ht-list" role="list">
        <a :for={r <- @needs} class="ht-prim need" role="listitem" href={r.href}>
          <span class="ht-lab">{r.label}</span><span class="ht-take">{r.text}</span>
          <span class="ht-who">{r.who}{if r.topic && r.topic != r.who, do: " · #{r.topic}"}</span>
          <.age at={r.at} />
        </a>
      </div>
    </section>
    """
  end

  attr :running, :list, required: true

  defp running(assigns) do
    ~H"""
    <section class="ht-sec" id="running" aria-label="Running now">
      <div class="ht-h">Running <span class="count">{length(@running)}</span></div>
      <div class="ht-list" role="list">
        <a :for={r <- @running} class="ht-prim run" role="listitem" href={r.href}>
          <span class="ht-st"><Sidebar.dot st={r.status} /></span><span class="ht-name">{r.name}</span>
          <span class="ht-take">{r.now || "working"}</span><span class="ht-who">{r.topic}</span>
          <span :if={JC.of(r)} class="ht-jb" title={JC.of(r)[:tip]}>⧗</span>
          <.age at={r.at} /><.cost v={r.cost} />
        </a>
      </div>
    </section>
    """
  end

  attr :at, :any, default: nil

  defp age(assigns) do
    ~H"""
    <time :if={@at} class="ht-age">{Pages.ago(@at)}</time><span :if={!@at} class="ht-age"></span>
    """
  end

  attr :v, :any, default: nil

  defp cost(assigns) do
    assigns = assign(assigns, :m, Sidebar.money(assigns.v))

    ~H"""
    <span class="ht-cost" title={@m != "" && "cost #{@m}"}>{@m}</span>
    """
  end

  # completed sessions are most of the tree and hidden until "show completed": rendered only once the browser asks
  defp shown(kids, true), do: kids
  defp shown(kids, _), do: Enum.reject(kids, &(&1[:done] && !&1.hot && is_nil(&1[:unread])))

  attr :n, :map, required: true
  attr :show_done, :boolean, default: false

  defp hnode(assigns) do
    n = assigns.n
    sess = n.kind != "topic"
    assigns = assign(assigns, x: n.kids != [], done: n[:done] || false, sess: sess)

    ~H"""
    <div class={node_class(@n, @x, @sess, @done)} role="none" data-key={@n.key} data-done-hide={@done && !@n.hot && is_nil(@n[:unread])} data-auto={if @n.hot, do: "1", else: "0"} data-x={@x}>
      <div class="ht-row">
        <button :if={@x} type="button" class="ht-tw" tabindex="-1" aria-hidden="true"><svg class="icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m9 6 6 6-6 6"/></svg></button>
        <span :if={!@x} class="ht-sp" aria-hidden="true"></span>
        <a class="ht-lbl" href={@n.href} role="treeitem" aria-level={@n.level} tabindex="-1">
          <span class="ht-st"><%= if @done do %><span class="ht-ck" aria-hidden="true">✔</span><% else %><Sidebar.dot st={@n.status} /><% end %></span>
          <span class="ht-name">{@n.name}</span>
          <span :if={@n[:now]} class={"ht-now k-#{@n[:now_kind]}"}>{@n[:now]}</span>
        </a>
        <Sidebar.mark :if={@sess} n={@n} />
        <JC.marker badge={JC.of(@n)} nid={to_string(if @n.kind == "topic", do: @n[:manager] || "", else: @n[:id] || "")} name={@n.name} class="sb-jobs ht-jobs" tabindex="-1" />
        <.age at={@n.at} /><.cost v={@n.cost} />
      </div>
      <div :if={@x} class="ht-kids" role="group"><.hnode :for={k <- shown(@n.kids, @show_done)} n={k} show_done={@show_done} /></div>
    </div>
    """
  end

  @doc false
  # a hot node with children is open from the first byte, as the client script would open it
  # when the browser has no saved choice: no reflow when the script runs
  def node_class(n, x, sess, done) do
    [
      "ht-node ht-#{n.kind}",
      done && "ht-done",
      n.hot && "hot",
      x && n.hot && "open",
      sess && n[:unread] == :report && n.status != "needs_you" && "unread"
    ]
  end
end
