defmodule PoliankaWeb.Attention.Nav do
  @moduledoc """
  The tab row at the top of the five attention pages: Sessions, Needs you (with its count), Findings,
  Loose ends, Activity and Table (the table view). Each tab is its own URL. Styles in `priv/static/attention.css`; one row at every
  width.
  """
  use Phoenix.Component

  @tabs [
    {:sessions, "/", "Sessions"},
    {:needs, "/needs", "Needs you"},
    {:findings, "/findings", "Findings"},
    {:loose, "/loose", "Loose ends"},
    {:activity, "/activity", "Activity"},
    {:table, "/table", "Table"}
  ]

  def tabs, do: @tabs

  attr :active, :atom, required: true
  attr :needs, :integer, default: nil

  def bar(assigns) do
    assigns = assign(assigns, :tabs, @tabs)

    ~H"""
    <nav class="attn-tabs" id="attn-tabs" aria-label="Pages">
      <a :for={{id, href, label} <- @tabs} href={href} class={if id == @active, do: "on"} data-tab={id}>
        {label}<i :if={id == :needs and is_integer(@needs) and @needs > 0}>{@needs}</i>
      </a>
    </nav>
    """
  end
end
