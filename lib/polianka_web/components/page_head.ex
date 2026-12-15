defmodule PoliankaWeb.Components.PageHead do
  @moduledoc """
  One page header for every session and topic tab (Chat, Overview, Research, Development):
  title row (phone drawer button, topic picture, `topic / name` with the status dot, inline chips, side
  chips) and tab bar. Same markup and CSS (`.shead-wrap.phd`) on every tab so nothing shifts when switching.

  Tabs are maps: `%{id, label, on, href}` (a link) or `%{id, label, on, click, value}` (a
  phx-click button), optional `n` (a small count after the label).
  """
  use Phoenix.Component

  attr :id, :string, default: nil
  attr :row_id, :string, default: nil
  attr :status, :string, default: nil
  attr :status_label, :string, default: nil
  attr :title, :any, required: true
  attr :pic_tid, :any, default: nil
  attr :topic, :any, default: nil, doc: "%{name, href}: the topic link before the title (a session page), or nil"
  attr :tabs, :list, default: []
  attr :tabs_id, :string, default: nil
  attr :tabs_label, :string, default: "Session views"
  slot :main
  slot :side
  slot :dec, doc: "open decisions (count + popover): next to the filters on Chat, in the side row elsewhere"
  slot :inner_block

  def head(assigns) do
    # Claims / Decisions filters: only on Chat tabs. Client-side (chat_ui.js): html.co / html.dc + localStorage plk.co / plk.dc,
    # CSS hides the rest. The dec slot (open decisions count + popover) sits next to them on Chat, in the side row elsewhere.
    assigns =
      assigns
      |> assign_new(:dec, fn -> [] end)
      |> assign(chat: Enum.any?(assigns.tabs, &(&1[:on] && &1[:label] == "Chat")))

    ~H"""
    <div class="shead-wrap phd" id={@id}>
      <div class="shead" id={@row_id}>
        <div class="sh-main">
          <button type="button" class="drawer-h" data-drawer-open aria-label="Open menu"><PoliankaWeb.Sidebar.icon name="menu" /></button>
          <PoliankaWeb.Sidebar.tpic :if={@pic_tid} tid={@pic_tid} prefs={PoliankaWeb.SidebarPrefs.get()} size="h" />
          <h1 class="who rp-title"><a :if={@topic} class="ttopic" href={@topic.href}>{@topic.name}</a><span :if={@topic} class="tsep">/</span><span :if={@status} class={"dot h-dot s-#{@status}"} title={@status_label || @status} role="img" aria-label={@status_label || @status}></span><span class="tname">{@title}</span></h1>
          {render_slot(@main)}
        </div>
        <div class="sh-side"><%= if !@chat do %>{render_slot(@dec)}<% end %>{render_slot(@side)}</div>
      </div>
      {render_slot(@inner_block)}
      <nav class="rp-tabs sess-tabs" id={@tabs_id} role="tablist" aria-label={@tabs_label}>
        <%= for t <- @tabs do %>
          <a :if={t[:href]} href={t.href} id={t.id} class={t[:on] && "on"} aria-current={t[:on] && "page"}>{t.label}<span :if={t[:n]} class="n">{t.n}</span></a>
          <button :if={!t[:href]} type="button" role="tab" id={t.id} class={t[:on] && "on"} aria-selected={to_string(!!t[:on])} phx-click={t.click} phx-value-t={t[:value]}>{t.label}<span :if={t[:n]} class="n">{t.n}</span></button>
        <% end %>
        <span :if={@chat} id="lvl" class="lvl" role="group" aria-label="Show only">
          <span id="lvl-b" class="lvl-b" phx-update="ignore"><button type="button" data-l="co" aria-pressed="false" title="Show only claims">Claims</button><button type="button" data-l="dc" aria-pressed="false" title="Show only decisions">Decisions</button></span>{render_slot(@dec)}
        </span>
      </nav>
    </div>
    """
  end
end
