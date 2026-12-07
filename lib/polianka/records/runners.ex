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
    # J: watch records (c11); the reconciler is idle while the topic's watch mode is "old"
    {:topic, ["watch"], Polianka.Watches.Reconciler, [sweep_ms: 30_000, state: &Polianka.Watches.Reconciler.state/1]}
  ]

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

        Supervisor.child_spec({Runner, base |> Keyword.merge(extra) |> state_for(store)}, id: {Runner, mod})
      end

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 10, max_seconds: 60)
  end

  # an entry's `state` may be a 1-arity function of the runner's store (state built from the store it runs on)
  defp state_for(o, store), do: if(is_function(o[:state], 1), do: Keyword.put(o, :state, o[:state].(store)), else: o)

  defp reader(owner, mod), do: owner <> "/" <> (mod |> Module.split() |> Enum.join("."))
end
