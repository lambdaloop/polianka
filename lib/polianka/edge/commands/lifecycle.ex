defmodule Polianka.Edge.Commands.Lifecycle do
  @moduledoc "Pure part of the pause / pause_all / close_topic family (step 10)."

  @doc "The topic a command addresses: its own key, args, or the topic of its session."
  @spec topic(map, map, String.t() | nil) :: String.t() | nil
  def topic(c, sessions, sid), do: c["topic"] || get_in(c, ["args", "topic"]) || get_in(sessions, [sid || "", "topic"])

  @doc "Sorted ids of the topic's live sessions (managers and roots included)."
  @spec live_ids(map, String.t(), [String.t()]) :: [String.t()]
  def live_ids(sessions, topic, live), do: Enum.sort(for s <- Map.values(sessions), s["topic"] == topic, s["status"] in live, do: s["id"])

  @doc "The sessions pause_all stops: live ones that are not manager or root."
  @spec pause_all_set(map, String.t(), [String.t()]) :: [String.t()]
  def pause_all_set(sessions, topic, live),
    do: Enum.sort(for s <- Map.values(sessions), s["topic"] == topic, s["role"] not in ["manager", "root"], s["status"] in live, do: s["id"])

  @doc "Whether a session can be paused: `:ok`, `:dup` or an error message."
  @spec pause_check(map | nil, String.t() | nil, [String.t()]) :: :ok | :dup | {:error, String.t()}
  def pause_check(nil, sid, _), do: {:error, "pause: unknown session #{inspect(sid)}"}
  def pause_check(%{"status" => "paused"}, _, _), do: :dup
  def pause_check(%{"status" => s}, sid, live), do: if(s in live, do: :ok, else: {:error, "pause: session #{sid} is #{s}"})

  @doc "Whether the close/pause_all command asks to resume / close immediately."
  @spec flag?(map, String.t()) :: boolean
  def flag?(c, key), do: get_in(c, ["args", key]) == true or c[key] == true

  @doc "Payload of the control.applied event."
  @spec control_applied(map, String.t(), String.t() | nil, [String.t()]) :: map
  def control_applied(c, op, node, affected),
    do: %{"cmd" => c["cmd_id"] || c["id"], "op" => op, "node" => node, "affected" => affected, "initiator" => c["actor"]}
end
