defmodule Polianka.Records.Runners do
  @moduledoc """
  One place that says which reconcilers run where (spec c14 day-0 contract). Each lane adds one entry to
  `@entries`; the topic node, the hub and the machine agent each start `Polianka.Records.Runners` once, with their
  home and store, so no lane edits a supervision tree.

  An entry is `{home, kinds, reconciler, opts}`: `home` is `:topic`, `:hub` or `:machine`; `kinds` the record kinds
  the reconciler owns there; `opts` extra `Polianka.Records.Runner` options. The owner identity comes from the
  context: `"node:<topic>"`, `"hub"` or `"machine:<host>"`.

  Runners always start; each reconciler checks its kinds' switch mode (`Polianka.Records.Switch`) and does nothing
  while it is `"old"`, so entries are safe to add before a kind is switched.
  """

  use Supervisor

  alias Polianka.Records.Runner

  # Lanes: add `{home, kinds, Module, opts}` here (one line each, keep sorted by lane).
  @entries [
    {:topic, ["session_settings", "topic_settings"], Polianka.Records.Settings.Reconciler,
     [name: Polianka.Records.Settings.Runner]},
    {:hub, ["presence"], Polianka.Records.Presence, state: %{store: Polianka.EventStore}},
    {:topic, ["message"], Polianka.Records.Message, state: &Polianka.Records.Runners.store_state/1},
    {:topic, ["wake"], Polianka.Records.D2.WakeReconciler, [sweep_ms: 10_000]},
    {:topic, ["ask_answer"], Polianka.Records.D2.AskAnswerReconciler, [sweep_ms: 15_000]},
    {:topic, ["page"], Polianka.Pages.Reconciler, []},
    # lane A: machine agent (lib/polianka/machine), releases and sandboxes of this machine
    {:machine, ~w(release), Polianka.Machine.Release, []},
    {:machine, ~w(sandbox), Polianka.Machine.Sandbox, []},
    {:machine, ["grant"], Polianka.Broker.Grants.Reconciler, []},
    {:hub, ["copy_check"], Polianka.TopicLink.CopyChecker, []},
    # lane E: requests (owner node:<topic>; each checks its switch and does nothing while "old")
    {:topic, ~w(land), Polianka.Records.Requests.Land, state: &Polianka.Records.Requests.runner_state/1},
    {:topic, ~w(prune), Polianka.Records.Requests.Prune, state: &Polianka.Records.Requests.runner_state/1},
    {:topic, ~w(adhoc), Polianka.Records.Requests.Adhoc, state: &Polianka.Records.Requests.runner_state/1},
    {:topic, ~w(spawn), Polianka.Records.Requests.Spawn, state: &Polianka.Records.Requests.runner_state/1},
    {:topic, ~w(handoff), Polianka.Records.Requests.Handoff, state: &Polianka.Records.Requests.runner_state/1},
    # action runs: the run host owns them (node:<topic>, or the hub for a hub-release run)
    {:topic, ~w(action), Polianka.Records.Requests.Action,
     [sweep_ms: 30_000, state: &Polianka.Records.Requests.runner_state/1]},
    {:hub, ~w(action), Polianka.Records.Requests.Action,
     [sweep_ms: 30_000, state: &Polianka.Records.Requests.runner_state/1]},
    # hub release runs (_hub_run): the hub starts each request id once and ends it from its verdict file
    {:hub, ~w(reload), Polianka.Records.Requests.Reload,
     [
       name: Polianka.Records.Requests.Reload.Runner,
       sweep_ms: 5_000,
       state: &Polianka.Records.Requests.runner_state/1
     ]},
    {:topic, ~w(session_run), Polianka.Records.Requests.SessionRun, state: &Polianka.Records.Requests.runner_state/1},
    # J: watch records (c11); the reconciler is idle while the topic's watch mode is "old"
    {:topic, ["watch"], Polianka.Watches.Reconciler, [sweep_ms: 30_000, state: &Polianka.Watches.Reconciler.state/1]},
    # H: topic home, move and meta
    {:topic, ["topic_home"], Polianka.TopicLink.HomeRec, [sweep_ms: 5_000]},
    {:hub, ["topic_move"], Polianka.TopicLink.MoveRec, [sweep_ms: 5_000]},
    {:hub, ["topic_meta"], Polianka.TopicLink.MetaRec, [sweep_ms: 60_000]}
  ]

  @doc "Reconciler state `%{store: store}` with the runner's own store (a topic node's is its `topic.db`)."
  def store_state(%{store: store}), do: %{store: store}

  @doc "Entries for `home` (test hook: `:persistent_term` `{#{inspect(__MODULE__)}, :test}` replaces the list)."
  def entries(home) do
    :persistent_term.get({__MODULE__, :test}, @entries)
    |> Enum.filter(fn {h, _kinds, mod, _opts} -> h == home and Code.ensure_loaded?(mod) end)
  end

  @doc """
  Options: `:home` (required), `:store` (required), `:owner` (required writer identity), `:state` (passed to every
  reconciler), `:name`.
  """
  def start_link(opts) do
    gen = if opts[:name], do: [name: opts[:name]], else: []
    Supervisor.start_link(__MODULE__, opts, gen)
  end

  def child_spec(opts),
    do: %{id: opts[:name] || {__MODULE__, opts[:owner]}, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @impl true
  def init(opts) do
    home = Keyword.fetch!(opts, :home)
    store = Keyword.fetch!(opts, :store)
    owner = Keyword.fetch!(opts, :owner)

    children =
      for {_h, kinds, mod, extra} <- entries(home) do
        base = [
          store: store,
          owner: owner,
          kinds: kinds,
          reconciler: mod,
          state: opts[:state],
          reader: reader(owner, mod)
        ]

        # an entry may build its reconciler state from the runner context (store, owner, home state)
        run_opts = with_state(Keyword.merge(base, extra), %{store: store, owner: owner, state: opts[:state]})
        Supervisor.child_spec({Runner, run_opts}, id: {Runner, mod})
      end

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 10, max_seconds: 60)
  end

  defp with_state(run_opts, ctx) do
    case run_opts[:state] do
      fun when is_function(fun, 1) -> Keyword.put(run_opts, :state, fun.(ctx))
      _ -> run_opts
    end
  end

  defp reader(owner, mod), do: owner <> "/" <> (mod |> Module.split() |> Enum.join("."))
end
