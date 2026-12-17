defmodule Polianka.Config.Schema do
  @moduledoc """
  Every tunable value, declared once: name, type, default, bounds, scopes, doc and group.

  `Polianka.Config.get/2` reads through this list. A key that is not here is an error, so a new tunable
  starts by adding a line here (`mix config.docs` regenerates `docs/config.md` from it).

  Types: `:ms` / `:seconds` / `:int` (non-negative integers, `min`/`max` apply), `:bool`, `:string`, `:path`,
  `:list`, `:map`, `:module`, `:fun`, `:any`. Scopes: `:global` (code default), `:user` (the user and project
  file may set it), `:topic` (a `config.set` event on a topic may override it for that topic), `:test` (test seam, named `test_*`,
  never read from files), `:deploy` (set in config/runtime.exs only: app env, never a file or topic). A default may be a 0-arity function for values
  computed from other keys.
  """

  defmodule Key do
    @moduledoc "One declared config key."
    @enforce_keys [:name, :type, :group, :scopes, :doc]
    defstruct [:name, :type, :default, :min, :max, :group, :scopes, :doc, restart?: false]

    @doc "Builds a key from its declaration tuple `{name, type, default, group, scopes, doc}`."
    def new({name, type, default, group, scopes, doc}), do: new(name, type, default, group, scopes, doc)

    @doc "Builds a key; the integer types get a minimum of 0."
    def new(name, type, default, group, scopes, doc) do
      min = if type in [:ms, :seconds, :int], do: 0
      %__MODULE__{name: name, type: type, default: default, min: min, group: group, scopes: scopes, doc: doc}
    end
  end

  @declared_in [
    Polianka.Config.Schema.Timeouts,
    Polianka.Config.Schema.Limits,
    Polianka.Config.Schema.Settings,
    Polianka.Config.Schema.Misc,
    Polianka.Config.Schema.Pages,
    Polianka.Config.Schema.Seams,
    Polianka.Config.Schema.Scheduler
  ]

  @groups [:models, :timeouts, :intervals, :limits, :policy, :paths, :repos, :features, :seams, :misc]

  @doc "Known groups in display order."
  def groups, do: @groups

  @doc "The `%Key{}` for `name`, or nil."
  def get(name), do: Map.get(index(), name)

  @doc "All keys, in group order then by name."
  def keys do
    Enum.sort_by(Map.values(index()), fn k -> {Enum.find_index(@groups, &(&1 == k.group)), k.name} end)
  end

  # cached per code version of the declaring modules: a hot-loaded schema module changes the
  # fingerprint, so the index is rebuilt once, and a lookup of an unknown key never rebuilds it
  defp index do
    fp = Enum.map(@declared_in, & &1.module_info(:md5))

    case :persistent_term.get({__MODULE__, :index}, nil) do
      {^fp, idx} ->
        idx

      _ ->
        idx = Map.new(declared(), fn k -> {k.name, k} end)
        :persistent_term.put({__MODULE__, :index}, {fp, idx})
        idx
    end
  end

  defp declared do
    Enum.flat_map(@declared_in, & &1.keys())
  end
end
