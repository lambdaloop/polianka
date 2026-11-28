defmodule PoliankaWeb.Attention.Groups do
  @moduledoc """
  Which group each topic belongs to in the Findings topic picker: "Bench" (experiments) or "Workshop"
  (the tools she builds, jcode and polianka). A per-topic setting she can change; one JSON map in the meta
  table (`attention:groups`). Topics without a setting fall back to the name rule: `jcode` and `polianka`
  are Workshop, everything else Bench.
  """
  @key "attention:groups"
  @workshop ~w(jcode polianka polianka-elixir)

  def groups, do: [{"bench", "Bench"}, {"workshop", "Workshop"}]

  @doc "The group id of a topic: the stored choice, else by name."
  def of(%{id: id, name: name}, saved \\ nil), do: Map.get(saved || load(), id) || default(name)

  def default(name), do: if(String.downcase(to_string(name)) in @workshop, do: "workshop", else: "bench")

  @doc "Topics split into `[{label, [topic]}]`, empty groups left out."
  def split(topics) do
    saved = load()
    by = Enum.group_by(topics, &of(&1, saved))
    for {id, label} <- groups(), by[id] not in [nil, []], do: {label, by[id]}
  end

  @doc "Move a topic to a group (`bench` or `workshop`)."
  def put(tid, group) when group in ["bench", "workshop"] do
    persist(Map.put(load(), to_string(tid), group))
  end

  def put(_, _), do: {:error, :unknown_group}

  def load do
    with {:ok, v} when is_binary(v) <- get(), {:ok, m} when is_map(m) <- JSON.decode(v) do
      m
    else
      _ -> %{}
    end
  end

  defp get do
    Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), @key)
  catch
    :exit, _ -> :error
  end

  defp persist(map) do
    Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), @key, JSON.encode!(map))
    :ok
  catch
    :exit, _ -> {:error, :store}
  end
end
