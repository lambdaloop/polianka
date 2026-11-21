defmodule PoliankaWeb.TopicLive do
  @moduledoc "/t/:tid/overview (and /t/:tid without a manager) : topic head, sessions tree, feed of posts and results (streamed, paged)."
  use Phoenix.LiveView
  import PoliankaWeb.HomeLive.Pages, only: [g: 2, ago: 1]
  alias PoliankaWeb.HomeLive.Pages

  @page 50

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")

    # /t/:tid opens the topic manager's session page, like the hub; this overview lives at /t/:tid/overview.
    with :manager <- socket.assigns[:live_action],
         {:ok, %{manager: mgr}} when is_binary(mgr) <- Pages.read(:topic, [tid]) do
      {:ok, push_navigate(socket, to: "/n/#{mgr}", replace: true)}
    else
      _ -> mount_overview(tid, socket)
    end
  end

  defp mount_overview(tid, socket) do
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)

    socket =
      socket
      |> assign(tid: tid, load_error: nil, cursor: nil)
      |> Pages.assign_read(:topic, :topic, [tid], %{})
      |> stream_configure(:feed, dom_id: &"fi-#{g(&1, :id)}")
      |> stream(:feed, [])
      |> load_feed(nil)

    {:ok, assign(socket, :page_title, title(socket.assigns.topic, tid))}
  end

  defp title(t, tid), do: Pages.topic_title(t, tid)

  defp load_feed(socket, before) do
    case Pages.read(:feed, [socket.assigns.tid, [before: before, limit: @page]]) do
      {:ok, %{} = page} ->
        items = g(page, :items) || g(page, :entries) || []
        socket |> stream(:feed, items, at: -1) |> assign(:cursor, g(page, :cursor))

      {:ok, items} when is_list(items) ->
        socket |> stream(:feed, items, at: -1) |> assign(:cursor, nil)

      {:error, why} ->
        assign(socket, :load_error, Pages.format_err(why))
    end
  end

  @impl true
  def handle_event("more", _, socket), do: {:noreply, load_feed(socket, socket.assigns.cursor)}

  @impl true
  def handle_info({:events, events}, socket) do
    feedy? = Enum.any?(events, &(String.starts_with?(to_string(g(&1, :type)), ["post.", "result."])))
    socket = if feedy?, do: socket |> stream(:feed, [], reset: true) |> load_feed(nil), else: socket

    {:noreply, Pages.assign_read(socket, :topic, :topic, [socket.assigns.tid], socket.assigns.topic)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @doc "Kind of a feed item: a post row carrying a result is a result."
  def kind(it), do: if(g(it, :result), do: "result", else: g(it, :kind) || "post")

  def result_id(it), do: g(g(it, :result), :id) || g(it, :result_id) || g(it, :id)
  def text(it), do: g(g(it, :result), :claim) || g(it, :claim) || g(it, :text) || g(it, :takeaway)

  @doc "Build a parent→children tree from session rows."
  def tree(sessions) do
    ids = MapSet.new(sessions, &g(&1, :id))
    by_parent = Enum.group_by(sessions, fn s -> if MapSet.member?(ids, g(s, :parent)), do: g(s, :parent) end)
    build(by_parent, nil, 1)
  end

  defp build(by_parent, parent, level) do
    for s <- Map.get(by_parent, parent, []), do: {s, level, build(by_parent, g(s, :id), level + 1)}
  end

  attr :nodes, :list, required: true
  attr :manager, :any, default: nil

  def tree_nodes(assigns) do
    ~H"""
    <div :for={{s, level, kids} <- @nodes} class={["ht-node ht-session", g(s, :id) == @manager && "ht-manager"]} data-key={g(s, :id)}>
      <div class="ht-row">
        <a class="ht-lbl" href={"/n/#{g(s, :id)}"} role="treeitem" aria-level={level}>
          <span class={"dot #{g(s, :status)}"} title={g(s, :status)}></span>
          <span class="ht-name">{g(s, :title) || g(s, :name) || g(s, :id)}</span>
        </a>
        <span class="ht-mode chip" :if={g(s, :mode)}>{g(s, :mode)}</span>
        <a class="small" href={"/n/#{g(s, :id)}/report"}>report</a>
      </div>
      <div class="ht-kids" role="group" :if={kids != []}><.tree_nodes nodes={kids} manager={@manager} /></div>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]} cur_topic={assigns[:cur_topic] || assigns[:tid]}>
    <div class="topic-page" id="topic">
      <div class="page-head">
        <div>
          <h1>{title(@topic, @tid)}</h1>
          <div class="sub">
            <a :if={g(@topic, :manager)} href={"/n/#{g(@topic, :manager)}"}>manager chat</a>
          </div>
        </div>
      </div>
      <nav class="subnav" aria-label="Topic pages">
        <a href={"/t/#{@tid}/results"}>Results</a>
        <a href={"/t/#{@tid}/ledger"}>Notes</a>
        <a href={"/t/#{@tid}/watches"}>Jobs</a>
        <a href={"/t/#{@tid}/studio"}>Studio</a>
        <a href={"/t/#{@tid}/media"}>Media</a>
        <a :if={(g(@topic, :spec_url) || g(g(@topic, :topic), :spec_url))} href={(g(@topic, :spec_url) || g(g(@topic, :topic), :spec_url))} id="spec-link">Spec</a>
        <a :if={!(g(@topic, :spec_url) || g(g(@topic, :topic), :spec_url))} href={"/t/#{@tid}/spec"} id="spec-link">Spec</a>
      </nav>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <div class="topic-grid">
        <section class="side-tree" role="tree" aria-label="Sessions" id="sessions">
          <h3>Sessions</h3>
          <.tree_nodes nodes={tree(g(@topic, :sessions) || [])} manager={g(@topic, :manager)} />
        </section>
        <section class="feed" aria-label="Feed">
          <h3>Feed</h3>
          <div id="feed" phx-update="stream">
            <div :for={{dom_id, it} <- @streams.feed} id={dom_id} class={"card feed-item fi-#{kind(it)}"}>
              <span class="chip">{kind(it)}</span>
              <strong :if={g(it, :takeaway) && kind(it) != "result"}>{g(it, :takeaway)}</strong>
              <a :if={kind(it) == "result"} href={"/r/#{result_id(it)}"}>{text(it)}</a>
              <span :if={kind(it) != "result"}>{g(it, :text)}</span>
              <span class="detail small muted">{g(it, :node_name) || g(it, :node)} · {ago(g(it, :at) || g(it, :created_at))}</span>
            </div>
          </div>
          <button :if={@cursor} class="btn" phx-click="more" id="feed-more">Older</button>
        </section>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
