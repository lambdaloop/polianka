defmodule PoliankaWeb.Read.AccessTimeline do
  @moduledoc """
  Read of the per-session access timeline (`Polianka.Access.Timeline`): the access-related events of one
  session, newest 500, built into ordered stages. Read-only.
  """
  alias Polianka.Access.Timeline
  alias PoliankaWeb.Read

  @limit 500

  @doc "`{:ok, %{entries: [entry]}}` for session `nid`, oldest first."
  @spec access_timeline(PoliankaWeb.Read.nid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result(%{entries: [map]})
  def access_timeline(nid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, rows} <- Read.q(sql(), [nid, @limit], t) do
      events = for [seq, ts, type, node, payload] <- rows, do: event(seq, ts, type, node, payload)
      {:ok, %{entries: Timeline.build(events, nid)}}
    end
  end

  @doc "The query: json fields are read only from rows whose payload is valid JSON (one bad row must not fail the read)."
  @spec sql() :: String.t()
  def sql do
    types = Enum.map_join(Timeline.types(), ",", &"'#{&1}'")
    j = fn path -> "CASE WHEN json_valid(payload) THEN json_extract(payload, '#{path}') END" end

    "SELECT rowid, ts, type, node, payload FROM events WHERE type IN (#{types}) AND (node = ?1 OR " <>
      "#{j.("$.session")} = ?1 OR #{j.("$.access.session")} = ?1 OR " <>
      "#{j.("$.ask")} IN (SELECT #{j.("$.id")} FROM events " <>
      "WHERE type = 'ask.created' AND (#{j.("$.session")} = ?1 OR " <>
      "#{j.("$.access.session")} = ?1))) ORDER BY rowid DESC LIMIT ?2"
  end

  defp event(seq, ts, type, node, payload) do
    %{"seq" => seq, "ts" => ts, "type" => type, "node" => node, "payload" => decode(payload)}
  end

  defp decode(p) when is_map(p), do: p

  defp decode(p) when is_binary(p) do
    case JSON.decode(p) do
      {:ok, m} when is_map(m) -> m
      _ -> %{}
    end
  end

  defp decode(_), do: %{}
end
