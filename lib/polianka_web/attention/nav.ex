defmodule PoliankaWeb.Attention.Nav do
  @moduledoc """
  The page links at the top of the sidebar: Sessions, Activity and Table (the table view). Each is its own
  URL; `PoliankaWeb.Sidebar` renders them in one row (`.side-nav`, styles in `priv/static/sidebar.css`).
  Needs you is the sidebar's "Needs you" pill, not a page link (its old `/needs` URL still works).
  """

  @tabs [
    {:sessions, "/", "Sessions"},
    {:activity, "/activity", "Activity"},
    {:table, "/table", "Table"}
  ]

  def tabs, do: @tabs
end
