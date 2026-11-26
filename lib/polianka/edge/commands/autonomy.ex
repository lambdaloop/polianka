defmodule Polianka.Edge.Commands.Autonomy do
  @moduledoc "Pure part of `set_autonomy` (step 10): validation and the events a session-level change publishes."

  @levels [nil, "hold", "ask", "assume"]

  @doc "`{:topic, topic, level}`, `{:session, node, level}` or `{:error, message}`; the caller checks the session exists."
  @spec plan(map, String.t() | nil) :: tuple
  def plan(c, sid) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(level)))
    node = if Map.has_key?(a, "node"), do: a["node"], else: sid
    lv = a["level"]
    topic = c["topic"] || a["topic"]

    cond do
      lv not in @levels -> {:error, "set_autonomy: level must be hold, ask, assume or null"}
      node != nil -> {:session, node, lv}
      is_binary(topic) -> {:topic, topic, lv}
      true -> {:error, "set_autonomy: topic required for a topic level"}
    end
  end

  @doc "`[{type, payload}]` published for a session whose level went `from` -> `to` (effective `eff`)."
  @spec session_events(map, String.t(), term, term, String.t()) :: [{String.t(), map}]
  def session_events(c, node, from, to, eff) do
    base = [
      {"session.status", %{"autonomy_effective" => eff}},
      {"autonomy.changed", %{"node" => node, "scope" => "session", "from" => from, "to" => to, "effective" => eff, "actor" => c["actor"], "via" => c["via"]}}
    ]

    if to == "hold",
      do: base ++ [{"control.applied", %{"cmd" => c["cmd_id"] || c["id"], "op" => "hold", "node" => node, "affected" => [node], "initiator" => c["actor"]}}],
      else: base
  end

  @doc "Topics that have autonomy state (a level or a pause_all record)."
  @spec topics(map) :: [String.t()]
  def topics(auto), do: Enum.sort(Enum.uniq(Map.keys(auto["topics"] || %{}) ++ Map.keys(auto["pause_all"] || %{})))

  @doc "The per-topic persistence key."
  @spec key(String.t()) :: String.t()
  def key(topic), do: "autonomy:" <> topic

  @doc "One topic's slice of the autonomy map: its level and pause_all record (nil parts dropped)."
  @spec slice(map, String.t()) :: map
  def slice(auto, topic) do
    parts = [{"level", get_in(auto, ["topics", topic])}, {"pause_all", get_in(auto, ["pause_all", topic])}]
    for {k, v} <- parts, v != nil, into: %{}, do: {k, v}
  end

  @doc "Puts per-topic slices over the legacy blob (slices win)."
  @spec merge(map, %{String.t() => map}) :: map
  def merge(blob, slices) do
    Enum.reduce(slices, blob, fn {topic, sl}, acc ->
      acc
      |> put_part("topics", topic, sl["level"])
      |> put_part("pause_all", topic, sl["pause_all"])
    end)
  end

  defp put_part(acc, _, _, nil), do: acc
  defp put_part(acc, part, topic, v), do: Map.update(acc, part, %{topic => v}, &Map.put(&1, topic, v))
end
