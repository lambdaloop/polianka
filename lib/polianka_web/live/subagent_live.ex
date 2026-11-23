defmodule PoliankaWeb.SubagentLive do
  @moduledoc """
  /n/:nid/sub/:sid : one sub-agent of a node (C21 / R49): its `subagents` row and the parent <-> agent messages
  the edge's job tracker read from the member's jcode session (`subagent_messages`). The full transcript stays on the
  workstation (`subagent_pull`); this page shows what the hub has.
  """
  use Phoenix.LiveView
  import PoliankaWeb.HomeLive.Pages, only: [g: 2]
  alias PoliankaWeb.Read

  # tests swap the read source (topic_of/1, table/2)
  defp src, do: Application.get_env(:polianka, :subagent_src, Read)

  defp ps(p, s), do: if(is_map(p), do: p, else: s["params"] || %{})

  @impl true
  def mount(params, session, socket) do
    p = ps(params, session)
    s = assign(socket, nid: p["nid"], sid: p["sid"], page_title: "Sub-agent")
    tid = case src().topic_of(p["nid"]) do {:ok, t} -> t; _ -> nil end
    if tid && connected?(s), do: PoliankaWeb.HomeLive.Pages.subscribe("topic:" <> tid)
    {:ok, s |> assign(tid: tid) |> load()}
  end

  @doc false
  def rows(tid, nid, sid) do
    pick = fn tab, f -> case tid && src().table(tid, tab) do {:ok, l} when is_list(l) -> Enum.filter(l, f); _ -> [] end end
    row = pick.("subagents", &(g(&1, :node) == nid and g(&1, :id) == sid)) |> List.first()
    msgs = pick.("subagent_messages", &(g(&1, :node) == nid and g(&1, :subagent) == sid)) |> Enum.sort_by(&{to_string(g(&1, :ts)), to_string(g(&1, :entry_id))})
    {row, msgs}
  end

  defp load(s) do
    {row, msgs} = rows(s.assigns.tid, s.assigns.nid, s.assigns.sid)
    assign(s, row: row, msgs: msgs)
  end

  @impl true
  def handle_info({:events, _}, s), do: {:noreply, load(s)}
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]}>
    <div class="topic-page" id="subagent-page">
      <div class="page-head">
        <h1>{(@row && g(@row, :name)) || @sid}</h1>
        <div class="sub"><a href={"/n/#{@nid}"}>{@nid}</a>
          <span :if={@row}> · {g(@row, :kind)} · <span id="sub-status">{g(@row, :status)}</span></span></div>
      </div>
      <p :if={@row && g(@row, :task)} class="sub" id="sub-task">{g(@row, :task)}</p>
      <p :if={@msgs == []} class="sub" id="sub-msgs-empty">No messages yet.</p>
      <div :for={m <- @msgs} class={"msg #{g(m, :dir)}"} id={"sm-#{g(m, :entry_id)}"}>
        <div class="sub small">{g(m, :from_name)} → {g(m, :to_name)} · {g(m, :ts)}</div>
        <pre class="wrap">{g(m, :text)}</pre>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
