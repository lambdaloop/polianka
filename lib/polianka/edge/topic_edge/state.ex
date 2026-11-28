defmodule Polianka.Edge.TopicEdge.State do
  @moduledoc """
  The state of a topic edge (`Edge.TopicEdge`): every key the process ever holds, in one struct. It is the
  state the single `Edge.Runtime` process held before step 10, scoped to one topic (`:topic`) of one node
  (`:inst`). `Edge.Node.Tick` keeps a base one (no topic) for the node-wide ticks.

  `new/1` builds the state at start, `migrate/1` turns any older state (a plain map from before the struct, a
  struct of an earlier `vsn`) into the current struct: keys that no longer exist are dropped, new ones take their
  default. `vsn` is bumped with every change of the fields (and `TopicEdge`'s `@vsn` with it).

  The record is flat on purpose: the runtime modules (roots, hosts, stale, restarts, sessions, commands) each
  read and update their own keys on every event, and a nested layout would add a copy per update without
  hiding anything.
  """

  # credo:disable-for-this-file Credo.Check.Warning.StructFieldAmount

  @enforce_keys [:o]
  defstruct vsn: 3,
            o: nil,
            db: nil,
            root: nil,
            stab: nil,
            stab_pid: nil,
            mirror: nil,
            server: nil,
            inst: nil,
            topic: "",
            autonomy: %{},
            roots: %{},
            root_fails: %{},
            hosts: %{},
            host_fails: %{},
            view_busy: MapSet.new(),
            mgr_relaunch: %{},
            topic_settings: %{},
            rehome_probing: nil,
            root_probing: nil,
            root_down: %{},
            root_slow: %{},
            builds: nil,
            builds_at: nil,
            builds_probing: nil,
            topic_stale: MapSet.new(),
            stale_waiters: MapSet.new(),
            respec: %{busy: nil, done: %{}, seen: %{}},
            ghost_swept: nil,
            io: %{},
            booted: false,
            boot_waiters: [],
            boot_roots: [],
            unattached_boot: false,
            refused: []

  @type t :: %__MODULE__{vsn: pos_integer(), o: term(), topic: String.t(), inst: atom() | nil}

  @current 4

  @doc "Every key of the state (the fields without `vsn`)."
  def keys, do: Map.keys(%__MODULE__{o: nil}) -- [:__struct__, :vsn]

  @doc "The state of a fresh process. `base` carries the keys that come from start (o, db, root, ...)."
  def new(base), do: migrate(base)

  @doc "The current struct from any older state: unknown (retired) keys are dropped, missing ones take the default."
  def migrate(%__MODULE__{vsn: @current} = st), do: st

  def migrate(%{} = st),
    do: struct(__MODULE__, st |> then(&if(is_struct(&1), do: Map.from_struct(&1), else: &1)) |> Map.put(:vsn, @current))
end
