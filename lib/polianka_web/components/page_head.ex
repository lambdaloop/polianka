defmodule PoliankaWeb.Components.PageHead do
  @moduledoc """
  One page header for every session and topic tab (Chat, Overview, Research, Development):
  crumb row, title row (status dot, title, inline chips, side chips), tab bar. Same markup and
  CSS (`.shead-wrap.phd`) on every tab so nothing shifts when switching.

  Tabs are maps: `%{id, label, on, href}` (a link) or `%{id, label, on, click, value}` (a
  phx-click button), optional `n` (a small count after the label).
  """
  use Phoenix.Component

  attr :id, :string, default: nil
  attr :row_id, :string, default: nil
  attr :status, :string, default: nil
  attr :status_label, :string, default: nil
  attr :title, :any, required: true
  attr :tabs, :list, default: []
  attr :tabs_id, :string, default: nil
  attr :tabs_label, :string, default: "Session views"
  slot :crumb
  slot :main
  slot :side
  slot :inner_block

  def head(assigns) do
    ~H"""
    <div class="shead-wrap phd" id={@id}>
      <div class="rp-crumb">{render_slot(@crumb)}</div>
      <div class="shead" id={@row_id}>
        <div class="sh-main">
          <h1 class="who rp-title"><span :if={@status} class={"dot h-dot s-#{@status}"} title={@status_label || @status} role="img" aria-label={@status_label || @status}></span>{@title}</h1>
          {render_slot(@main)}
        </div>
        <div class="sh-side">{render_slot(@side)}</div>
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
