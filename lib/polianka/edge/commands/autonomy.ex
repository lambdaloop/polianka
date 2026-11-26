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
end
