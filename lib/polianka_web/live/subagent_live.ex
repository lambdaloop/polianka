defmodule PoliankaWeb.SubagentLive do
  @moduledoc """
  /n/:nid/sub/:sid : one sub-agent of a node (C21 / R49): its `subagents` row and the parent <-> agent messages
  the edge's job tracker read from the member's jcode session (`subagent_messages`). The full transcript stays on the
  workstation: once connected the page asks for it (`subagent_pull`, TS subagents.pull) and shows the pulled
  transcript (or a task's log tail) below what the hub has; "Pull again" asks for the next page. Nothing is stored.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import Bitwise, only: [<<<: 2]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.Read

  # tests swap the read source (topic_of/1, table/2)
  defp src, do: Polianka.Config.get(:test_subagent_src) || Read

  defp ps(p, s), do: if(is_map(p), do: p, else: s["params"] || %{})

  @impl true
  def mount(params, session, socket) do
    p = ps(params, session)
    s = assign(socket, nid: p["nid"], sid: p["sid"], page_title: "Sub-agent")

    tid =
      case src().topic_of(p["nid"]) do
        {:ok, t} -> t
        _ -> nil
      end

    if tid && connected?(s), do: PoliankaWeb.HomeLive.Pages.subscribe("topic:" <> tid)
    s = s |> assign(tid: tid, pulled: [], log: nil, more: false, pull: nil) |> load()
    {:ok, if(connected?(s) and s.assigns.row, do: pull(s), else: s)}
  end

  @max_page 2 <<< 20

  defp pull(s) do
    {nid, sid} = {s.assigns.nid, s.assigns.sid}

    since =
      case List.last(s.assigns.pulled) do
        %{"id" => id} -> id
        _ -> nil
      end

    s
    |> assign(pull: :busy)
    |> start_async(:pull, fn ->
      PoliankaWeb.HostPull.run(nid, "subagent_pull", %{"subagent" => sid, "since" => since, "max_bytes" => @max_page})
    end)
  end

  @impl true
  def handle_async(:pull, {:ok, {:ok, %{} = d}}, s) do
    ents = for e <- List.wrap(d["entries"]), is_map(e), do: e
    seen = MapSet.new(s.assigns.pulled, & &1["id"])

    {:noreply,
     assign(s,
       pull: :ok,
       pulled: s.assigns.pulled ++ Enum.reject(ents, &(&1["id"] && MapSet.member?(seen, &1["id"]))),
       log: d["log"] || s.assigns.log,
       more: d["more"] == true
     )}
  end

  def handle_async(:pull, {:ok, {:error, why}}, s), do: {:noreply, assign(s, pull: {:error, to_string(why)})}
  def handle_async(:pull, {:exit, why}, s), do: {:noreply, assign(s, pull: {:error, inspect(why)})}

  @impl true
  def handle_event("pull", _, s), do: {:noreply, if(s.assigns.pull == :busy or !s.assigns.row, do: s, else: pull(s))}

  @doc false
  def rows(tid, nid, sid) do
    pick = fn tab, f ->
      case tid && src().table(tid, tab) do
        {:ok, l} when is_list(l) -> Enum.filter(l, f)
        _ -> []
      end
    end

    row = pick.("subagents", &(g(&1, :node) == nid and g(&1, :id) == sid)) |> List.first()

    msgs =
      pick.("subagent_messages", &(g(&1, :node) == nid and g(&1, :subagent) == sid))
      |> Enum.sort_by(&{to_string(g(&1, :ts)), to_string(g(&1, :entry_id))})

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
    <PoliankaWeb.Layouts.app side={@side}>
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
      <section :if={@row} id="sub-pull">
        <h2>From the workstation <button type="button" class="tcbtn" phx-click="pull" disabled={@pull == :busy}>{if @more, do: "Pull more", else: "Pull again"}</button></h2>
        <p :if={@pull == :busy} class="sub" id="sub-pull-busy">Asking the workstation…</p>
        <p :if={match?({:error, _}, @pull)} class="sub" id="sub-pull-err">Could not pull: {elem(@pull, 1)}; showing what the hub has.</p>
        <pre :if={@log} class="wrap" id="sub-log">{@log}</pre>
        <div :for={e <- @pulled} class={"msg #{e["role"]}"} id={"sp-#{e["id"]}"}>
          <div class="sub small">{e["role"]} · {e["ts"]}</div>
          <pre class="wrap">{e["text"]}</pre>
        </div>
      </section>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
