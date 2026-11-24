defmodule PoliankaWeb.LiveDefaults do
  @moduledoc """
  Module-level on_mount: default (nil) the given assigns so templates can use `@side` etc.
  instead of `assigns[:side]`, which disables LiveView change tracking. Runs after the
  live_session hooks (and also under live_isolated), and never overrides an existing value.
  """
  import Phoenix.Component, only: [assign_new: 3]

  def on_mount(keys, _params, _session, socket) when is_list(keys) do
    {:cont, Enum.reduce(keys, socket, fn k, s -> assign_new(s, k, fn -> nil end) end)}
  end
end
