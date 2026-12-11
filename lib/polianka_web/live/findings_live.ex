defmodule PoliankaWeb.FindingsLive do
  @moduledoc """
  /findings/:tid : what each session of a topic found. A topic picker (grouped Bench and Workshop), then one row
  per session with a report or a claim: thumbnail of its first figure, name, an "open" tag until it is complete,
  and its headline, under day labels, newest first. Ruled-out claims sit under their session, struck through,
  with "because: ...". A session row opens /findings/:tid/:nid with every claim of that session.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  # a claim row opens in the full-card popup (PoliankaWeb.ClaimLookup reads it in @tid)
  on_mount PoliankaWeb.CardPop
  alias PoliankaWeb.Attention.{Findings, Groups, Needs}
  alias PoliankaWeb.Read.Marks

  @impl true
  def mount(_p, _s, socket) do
    {:ok,
     assign(socket, page_title: "Findings", rows: [], row: nil, error: nil, groups: [], mine: nil, count: Needs.count())}
  end

  @impl true
  def handle_params(p, _uri, socket) do
    side = socket.assigns.side
    tid = p["tid"] || default_topic(side)
    topic = Enum.find(side, &(&1.id == tid))
    {:noreply, socket |> assign(tid: tid, topic: topic, nid: p["nid"]) |> grouped() |> load()}
  end

  # the topic picker's groups and the open topic's own group, read once per visit and after a move
  defp grouped(socket) do
    topic = socket.assigns.topic
    topics = Enum.map(socket.assigns.side, &%{id: &1.id, name: &1.name})
    mine = topic && Groups.of(%{id: topic.id, name: topic.name})
    assign(socket, groups: Groups.split(topics), mine: mine)
  end

  defp default_topic(side) do
    case side do
      [t | _] -> t.id
      _ -> nil
    end
  end

  defp load(%{assigns: %{topic: nil}} = socket), do: assign(socket, rows: [], row: nil, error: nil)

  defp load(%{assigns: %{tid: tid, nid: nil}} = socket) do
    case Findings.topic(tid) do
      {:ok, rows} -> assign(socket, rows: rows, row: nil, error: nil)
      {:error, e} -> assign(socket, rows: [], row: nil, error: inspect(e))
    end
  end

  defp load(%{assigns: %{tid: tid, nid: nid}} = socket) do
    case Findings.session(tid, nid) do
      {:ok, row} -> assign(socket, row: Map.put(row, :marks, Marks.present(Marks.counts(nid))), rows: [], error: nil)
      :error -> assign(socket, row: nil, rows: [], error: "No findings for this session yet.")
      {:error, e} -> assign(socket, row: nil, rows: [], error: inspect(e))
    end
  end

  @impl true
  def handle_event("topic", %{"topic" => tid}, socket), do: {:noreply, push_patch(socket, to: "/findings/#{tid}")}

  def handle_event("group", %{"group" => g}, socket) do
    Groups.put(socket.assigns.tid, g)
    {:noreply, grouped(socket)}
  end

  @impl true
  def handle_info(_, socket), do: {:noreply, socket}

  # rows grouped under day labels, keeping the newest-first order
  defp by_day(rows), do: rows |> Enum.chunk_by(&Findings.day(&1.at)) |> Enum.map(&{Findings.day(hd(&1).at), &1})

  defp other("bench"), do: "workshop"
  defp other(_), do: "bench"
  defp label("bench"), do: "Bench"
  defp label(_), do: "Workshop"

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic} mainclass="attn-main" tab={:findings}>
      <div class="attn" id="attn-findings">
        <form class="attn-pick" id="pick-form" phx-change="topic">
          <select name="topic" id="topic-pick" aria-label="Topic">
            <optgroup :for={{label, ts} <- @groups} label={label}>
              <option :for={t <- ts} value={t.id} selected={t.id == @tid}>{t.name}</option>
            </optgroup>
          </select>
          <span :if={@mine} class="attn-group">
            in {label(@mine)} ·
            <button type="button" class="lnk" phx-click="group" phx-value-group={other(@mine)}>move to {label(other(@mine))}</button>
          </span>
        </form>
        <p :if={@error} class="attn-msg" id="load-error">{@error}</p>
        <.session_page :if={@row} row={@row} topic={@topic} />
        <.topic_page :if={@topic && @row == nil && @error == nil} rows={@rows} tid={@tid} />
        <PoliankaWeb.CardPop.popup cards={[]} pop={assigns[:card_pop]} extra={assigns[:card_extra]} />
      </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :rows, :list, required: true
  attr :tid, :string, required: true

  defp topic_page(assigns) do
    assigns = assign(assigns, :days, by_day(assigns.rows))

    ~H"""
    <h1 class="attn-h">Findings</h1>
    <p :if={@rows == []} class="attn-empty" id="empty">Nothing reported in this topic yet.</p>
    <section :for={{day, rows} <- @days} class="fd-day">
      <div class="day">{day}</div>
      <div :for={r <- rows} class="r" id={"f-#{r.nid}"}>
        <a class="rl" href={"/findings/#{@tid}/#{r.nid}"}>
          <span :if={r.thumb} class="th"><img src={r.thumb.src} alt="" loading="lazy" /></span>
          <span class="tx">
            <span class="nm">{r.name}<span :if={r.open} class="tag o">open</span></span>
            <span class="hl">{r.headline}</span>
          </span>
        </a>
        <p :for={x <- r.ruled_out} class="ro"><s>{x.title}</s><span :if={x.reason not in [nil, ""]}> because: {x.reason}</span></p>
      </div>
    </section>
    """
  end

  attr :row, :map, required: true
  attr :topic, :map, required: true

  defp session_page(assigns) do
    ~H"""
    <a class="bk" href={"/findings/#{@topic.id}"}>← {@topic.name}</a>
    <h1 class="attn-h">{@row.name}<span :if={@row.open} class="tag o">open</span></h1>
    <p :if={@row[:marks] not in [nil, []]} class="fd-marks" id="fd-marks">
      <span :for={{k, n} <- @row.marks} class={"chip mark mark-#{k}"} id={"fd-mark-#{k}"} title={"#{Marks.title(k)}: #{n}"}>{Marks.label(k)} {n}</span>
    </p>
    <p :if={@row.headline} class="big">{@row.headline}</p>
    <div :for={c <- @row.claims} class={["cl", c.ruled && "ruled"]} id={"c-#{c.id}"}>
      <a :if={c.thumb} class="fig" href={c.thumb.full}><img src={c.thumb.src} alt="" loading="lazy" /></a>
      <div class="ct" phx-click="pop" phx-value-id={c.id} role="button" tabindex="0">
        <div class="cd">{Findings.day(c.at)}</div>
        <div class={["ctt", c.ruled && "struck"]}>{c.title}</div>
        <p :if={c.summary not in [nil, "", c.title]} class="mut">{c.summary}</p>
        <p :if={c.ruled} class="why">ruled out: {c.reason}</p>
      </div>
    </div>
    """
  end
end
