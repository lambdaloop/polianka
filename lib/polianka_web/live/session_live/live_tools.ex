defmodule PoliankaWeb.SessionLive.LiveTools do
  @moduledoc """
  Live-first tool rows on the session page (spec 11, I11). A live tool event (`{:stream, nid, ev}`, flag `:live_tools`)
  becomes the same transcript row the durable event will produce (`tc:<call_id>`, `tr:<call_id>`): the page stream
  updates that dom id in place, so reconciliation never duplicates. A row whose durable event has not arrived after
  `unconfirmed_ms/0` is re-rendered marked unconfirmed (never dropped).
  """
  alias Polianka.EdgeLink.Native
  alias Polianka.Flags

  @unconfirmed_ms 30_000

  def unconfirmed_ms, do: @unconfirmed_ms

  @doc "Page entries for a live tool event, or [] when the flag is off."
  def entries(nid, tid, ev) do
    if is_binary(tid) and Flags.on?(tid, :live_tools) do
      for e <- Native.live_entries(ev) do
        %{"node" => nid, "entry_id" => e["entry_id"], "ord" => nil, "ts" => e["ts"]}
        |> Map.merge(%{"kind" => e["kind"], "role" => e["role"], "body" => e})
      end
    else
      []
    end
  end

  @doc "The page entry for call `cid` marked unconfirmed (from the stored live row), or nil."
  def unconfirmed(live, cid) do
    case (live || %{})[cid] do
      %{"body" => %{"tool" => t} = b} = row -> %{row | "body" => %{b | "tool" => Map.put(t, "unconfirmed", true)}}
      _ -> nil
    end
  end

  @doc "Forget live calls whose stored row (a numeric `ord`) is now in `entries`."
  def settle(live, _entries) when live in [nil, %{}], do: live

  def settle(live, entries) do
    stored = for e <- entries, is_number(e["ord"] || e[:ord]), into: MapSet.new(), do: to_string(e["entry_id"] || e[:entry_id])
    Map.reject(live, fn {cid, _} -> MapSet.member?(stored, "tc:" <> cid) end)
  end

  @doc "Schedule the unconfirmed check for each call row in `rows`."
  def arm_unconfirmed(rows) do
    for %{"kind" => "tool_call", "body" => %{"tool" => %{"call_id" => c} = t}} <- rows, !t["unconfirmed"] do
      Process.send_after(self(), {:tool_unconfirmed, c}, unconfirmed_ms())
    end

    :ok
  end

  @doc "Remember the call rows of a live event (`cid => row`)."
  def track(live, rows) do
    Enum.reduce(rows, live || %{}, fn
      %{"kind" => "tool_call", "body" => %{"tool" => %{"call_id" => c}}} = r, acc -> Map.put(acc, c, r)
      _, acc -> acc
    end)
  end
end
