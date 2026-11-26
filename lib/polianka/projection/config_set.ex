defmodule Polianka.Projection.ConfigSet do
  @moduledoc """
  Reducer of `config.set`: the per-topic overrides of tunables (`Polianka.Config`, layer "topic").

  The overrides live in the projection's aux map under `:config` (`%{key_atom => value}`), so they are
  checkpointed with it and an older state without the entry reads as `%{}` (no migration on hot reload).
  An event whose key is unknown, not topic-scoped or whose value fails the schema is ignored, so a
  user-only key can never be overridden by a hand-written event. A nil value clears the override.
  """
  alias Polianka.Config
  alias Polianka.Projection.Db

  @doc "Fold one `config.set` event."
  def config_set(st, ev) do
    p = ev["payload"] || %{}

    case Config.validate_topic(to_string(p["key"]), p["value"]) do
      {:ok, key} ->
        Db.update_aux(st, :config, %{}, fn m ->
          if is_nil(p["value"]), do: Map.delete(m, key), else: Map.put(m, key, p["value"])
        end)

      {:error, _} ->
        st
    end
  end

  @doc "The overrides a projection state holds, `%{atom => value}`."
  def config(st), do: Map.get(st.aux, :config, %{})
end
