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
  slot :inner_block

  def head(assigns) do
    # "Claims only" toggle (Lili 04:50): only on Chat tabs. Client-side: html.co + localStorage plk.co, CSS hides the rest.
    assigns = assign(assigns, chat: Enum.any?(assigns.tabs, &(&1[:on] && &1[:label] == "Chat")))

    ~H"""
    <div class="shead-wrap phd" id={@id}>
      <div class="shead" id={@row_id}>
        <div class="sh-main">
          <button type="button" class="drawer-h" data-drawer-open aria-label="Open menu"><PoliankaWeb.Sidebar.icon name="menu" /></button>
          <PoliankaWeb.Sidebar.tpic :if={@pic_tid} tid={@pic_tid} prefs={PoliankaWeb.SidebarPrefs.get()} size="h" />
          <h1 class="who rp-title"><a :if={@topic} class="ttopic" href={@topic.href}>{@topic.name}</a><span :if={@topic} class="tsep">/</span><span :if={@status} class={"dot h-dot s-#{@status}"} title={@status_label || @status} role="img" aria-label={@status_label || @status}></span><span class="tname">{@title}</span></h1>
          {render_slot(@main)}
        </div>
        <div class="sh-side"><button :if={@chat} type="button" class="co-btn" id="co-btn" phx-update="ignore" title="Show only claims in the chat" onclick="var h=document.documentElement,on=h.classList.toggle('co');try{localStorage.setItem('plk.co',on?'1':'')}catch(e){}">Claims only</button>{render_slot(@side)}</div>
      </div>
      {render_slot(@inner_block)}
      <nav class="rp-tabs sess-tabs" id={@tabs_id} role="tablist" aria-label={@tabs_label}>
        <%= for t <- @tabs do %>
          <a :if={t[:href]} href={t.href} id={t.id} class={t[:on] && "on"} aria-current={t[:on] && "page"}>{t.label}<span :if={t[:n]} class="n">{t.n}</span></a>
          <button :if={!t[:href]} type="button" role="tab" id={t.id} class={t[:on] && "on"} aria-selected={to_string(!!t[:on])} phx-click={t.click} phx-value-t={t[:value]}>{t.label}<span :if={t[:n]} class="n">{t.n}</span></button>
        <% end %>
      </nav>
    </div>
    """
  end
end
