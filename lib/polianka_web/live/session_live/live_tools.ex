defmodule PoliankaWeb.SessionLive.LiveTools do
  @moduledoc """
  Live tool rows on the session page (spec 11, I11). A call's running row (`tool_start`, `tool_exec`) shows live as the
  transcript row the durable event will produce (`tc:<call_id>`), so the stored row replaces it in place. A finished
  call (`tool_done`) adds no live row: the page keeps only the rows the store has, so a refresh shows the same rows.
  A running row whose call finished and whose stored row has not arrived after `settle_ms/0` is removed.
  """
  alias Polianka.EdgeLink.Native

  @settle_ms 30_000

  def settle_ms, do: @settle_ms

  @doc "Page entries for a live tool event: the running row of a call, or [] for a finished call or without a topic."
  def entries(nid, tid, ev) do
    if is_binary(tid) and Map.get(ev, "ev") != "tool_done" do
      for e <- Native.live_entries(ev) do
        %{"node" => nid, "entry_id" => e["entry_id"], "ord" => nil, "ts" => e["ts"]}
        |> Map.merge(%{"kind" => e["kind"], "role" => e["role"], "body" => e})
      end
    else
      []
    end
  end

  @doc "Forget live calls whose stored row (a numeric `ord`) is now in `entries`."
  def settle(live, _entries) when live in [nil, %{}], do: live

  def settle(live, entries) do
    stored =
      for e <- entries, is_number(e["ord"] || e[:ord]), into: MapSet.new(), do: to_string(e["entry_id"] || e[:entry_id])

    Map.reject(live, fn {cid, _} -> MapSet.member?(stored, "tc:" <> cid) end)
  end

  @doc "Schedule the removal of a call's running row once it finished and the store still lacks it. Returns the timer or nil."
  def arm_settle(%{"ev" => "tool_done", "call_id" => c}) when is_binary(c) and c != "",
    do: Process.send_after(self(), {:tool_settle, c}, settle_ms())

  def arm_settle(_ev), do: nil

  @doc "Remember the running call rows of a live event (`cid => row`)."
  def track(live, rows) do
    Enum.reduce(rows, live || %{}, fn
      %{"kind" => "tool_call", "body" => %{"tool" => %{"call_id" => c}}} = r, acc -> Map.put(acc, c, r)
      _, acc -> acc
    end)
  end
end
