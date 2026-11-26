defmodule Polianka.Edge.Runtime.State do
  @moduledoc """
  The shape of a topic edge's state (`Edge.TopicEdge`): every key the process ever holds, in one place. It is the
  state the single `Edge.Runtime` process held before step 10, scoped to one topic (`:topic`) of one node (`:inst`).

  `new/1` builds the state at start, `migrate/1` fills in any key a state from an older version lacks
  (hot reload keeps the old map, so a key added later must get its default here).
  """

  @keys [
    :o, :db, :root, :stab, :stab_pid, :autonomy, :roots, :root_fails, :hosts, :host_fails, :mirror, :server,
    :view_busy,
    # added after the first version: kept by Map.put at run time before this module existed
    :mgr_relaunch, :topic_settings, :rehome_probing, :root_probing, :root_down, :root_slow,
    :builds, :builds_at, :builds_probing, :topic_stale, :stale_waiters,
    # formerly process dictionary keys
    :respec, :ghost_swept, :io,
    # step 10: the topic edge's own identity and boot bookkeeping
    :topic, :inst, :booted, :boot_waiters, :boot_roots
  ]

  @doc "Every key of the state."
  def keys, do: @keys

  @doc "The state of a fresh process. `base` carries the keys that come from start (o, db, root, ...)."
  def new(base), do: migrate(base)

  @doc "Add the default of every key the state lacks; drop keys that no longer exist."
  def migrate(st) when is_map(st) do
    st
    |> Map.drop([:tasks, :runtimes, :locks, :sessions, :dirty, :index_dirty, :flush_ref])
    |> then(&Enum.reduce(defaults(), &1, fn {k, v}, acc -> Map.put_new(acc, k, v) end))
  end

  defp defaults do
    [
      autonomy: %{}, roots: %{}, root_fails: %{}, hosts: %{}, host_fails: %{},
      view_busy: MapSet.new(), mgr_relaunch: %{}, topic_settings: %{}, rehome_probing: nil,
      root_probing: nil, root_down: %{}, root_slow: %{}, builds: nil, builds_at: nil, builds_probing: nil,
      topic_stale: MapSet.new(), stale_waiters: MapSet.new(), respec: %{busy: nil, done: %{}, seen: %{}}, ghost_swept: nil, io: %{},
      topic: "", inst: nil, booted: false, boot_waiters: [], boot_roots: []
    ]
  end
end
