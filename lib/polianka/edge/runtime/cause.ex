defmodule Polianka.Edge.Runtime.Cause do
  @moduledoc """
  Why a session was stopped, paused or relaunched, written down where it happens (architecture B0, R3).

  A cause is a small string-keyed map: `"kind"` plus whatever the call site knows (`"actor"`, `"via"`, `"detail"`,
  `"now"`, `"lease"`). It travels two ways: a structured log line (`edge cause: ...`, one per stop or close) and a
  `"cause"` key in the payload of the `session.paused` / `session.stopped` events published at the same place
  (`SessionLifecyclePayload` allows extra keys). A queued close carries its cause on the session row
  (`"close_cause"`), so the later stop, which runs in another process and another tick, still names who asked.

  Kinds in use: `close_topic` (a close command, `now` or queued), `queued_close` (a queued close ran),
  `manager_close_fired` (a pending manager_close restart ran, `lease` tells whether a TUI held the lease),
  `watchdog_relaunch` (the manager watchdog), `migration_window` (a window closed the topic), `kill`, `complete_session`, `pause`, `holder_gone`, `unknown`.
  """
  require Logger

  @type t :: %{required(String.t()) => term}

  @doc "A cause of `kind` with the non-nil `attrs` (string keys)."
  @spec new(String.t(), map) :: t
  def new(kind, attrs \\ %{}) when is_binary(kind) do
    attrs |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new() |> Map.put("kind", kind)
  end

  @doc "A cause of `kind` for the command `c`: its actor and via. A command may name its own kind in `\"cause\"` (`migration_window`)."
  @spec from_command(String.t(), map, map) :: t
  def from_command(kind, c, attrs \\ %{}) do
    kind = if is_binary(c["cause"]), do: c["cause"], else: kind
    new(kind, Map.merge(%{"actor" => c["actor"], "via" => c["via"]}, attrs))
  end

  @doc "The cause stored on a session row, or `unknown` when none was recorded."
  @spec of_row(map | nil) :: t
  def of_row(%{"close_cause" => %{} = c}), do: c
  def of_row(_), do: new("unknown")

  @doc "The cause of a pending manager_close restart firing: the close that queued it and whether a TUI held the lease."
  @spec manager_close_fired(map, boolean) :: t
  def manager_close_fired(row, lease?), do: new("manager_close_fired", %{"queued" => of_row(row), "lease" => lease?})

  @doc "The payload key published with a lifecycle event."
  @spec payload(t) :: map
  def payload(cause), do: %{"cause" => cause}

  @doc "One structured line: `edge cause: kind=close_topic topic=T sid=S actor=lili via=cli`."
  @spec log(String.t() | nil, String.t() | nil, t) :: :ok
  def log(topic, sid, cause) do
    Logger.info("edge cause: " <> line(Map.merge(%{"topic" => topic, "sid" => sid}, cause)))
  end

  @doc false
  def line(map) do
    {kind, rest} = Map.pop(map, "kind")

    pairs =
      for {k, v} <- Enum.sort(rest), not is_nil(v), do: "#{k}=#{value(v)}"

    Enum.join(["kind=#{kind}" | pairs], " ")
  end

  defp value(v) when is_binary(v), do: v
  defp value(v) when is_map(v), do: "{" <> line(Map.put_new(v, "kind", "?")) <> "}"
  defp value(v), do: inspect(v, limit: 5)
end
