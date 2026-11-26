defmodule Polianka.Projection.MessageStatus do
  @moduledoc """
  Reducer for the `message_status` table: one row per command id with the bubble state
  (`sending`, `queued`, `delivered`, `read`, `failed`, `expired`). Rows are created by any event of the
  message (so event order and duplicates do not matter) and only move forward by rank, so a replay,
  a permutation or a duplicate gives the same final row. `Polianka.Bubble.status/2` is the one reader.
  """
  import Polianka.Projection.Util
  alias Polianka.Projection.Db

  @table "message_status"
  # {state, reason} -> rank; queued reasons have their own ranks so ties resolve the same in any order
  @queued_reasons %{"held" => 11, "starting" => 12, "restarting" => 13}
  @states %{"sending" => 0, "queued" => 10, "delivered" => 20, "read" => 30, "failed" => 40, "expired" => 50}

  def table, do: @table
  def rank(state), do: Map.get(@states, state, 0)

  @hub %{
    "ok" => {"delivered", 20},
    "error" => {"failed", 40},
    "failed" => {"failed", 40},
    "dead" => {"failed", 40},
    "expired" => {"expired", 50}
  }

  @doc """
  Seed rows for commands that predate the log events (hub_command entities from before step 06), so the
  flag-on reader does not show them as `sending`. Existing rows are left alone; replayed events still
  move rows forward by rank.
  """
  def backfill(st, commands) do
    Enum.reduce(commands, st, fn {id, c}, acc ->
      with {state, rank} <- Map.get(@hub, c["status"]), nil <- Db.get(acc, @table, id) do
        ts = c["ts"] || c["at"] || c["created_at"]

        row = %{
          "cmd_id" => id,
          "session" => c["node"] || c["target"],
          "topic" => c["topic"],
          "state" => state,
          "rank" => rank
        }

        {acc, _} =
          Db.insert_ignore(acc, @table, Map.merge(row, %{"since" => ts, "reason" => c["reason"], "attempts" => 0}))

        acc
      else
        _ -> acc
      end
    end)
  end

  def command_created(st, ev) do
    p = ev["payload"]
    attempt = Polianka.Commands.Shadow.attempt(p["cmd"] || %{})
    st = if attempt > 1, do: retried(st, cid(p), attempt), else: st
    touch(st, ev, cid(p), {"sending", nil, 0}, p)
  end

  # the one ordered step in an otherwise order-free reducer: a retry of the same id (attempt > 1) puts a failed
  # or expired bubble back to sending, so the new attempt's events can move it forward again
  defp retried(st, id, attempt) do
    case Db.get(st, @table, id) do
      %{"state" => s} when s in ["failed", "expired"] ->
        Db.update(st, @table, id, %{
          "state" => "sending",
          "rank" => 0,
          "reason" => nil,
          "delivered_at" => nil,
          "read_at" => nil,
          "attempts" => attempt
        })

      _ ->
        st
    end
  end

  def command_result(st, ev) do
    p = ev["payload"]

    case p["state"] do
      # v2: jcode accepted it (disposition steer / follow_up / turn): still waiting for the injection ack
      "accepted" ->
        touch(st, ev, cid(p), {"queued", p["reason"], 10}, p)

      s when s in ["queued", "held", "starting", "restarting"] ->
        touch(
          st,
          ev,
          cid(p),
          {"queued", p["reason"] || if(s == "queued", do: nil, else: s), Map.get(@queued_reasons, s, 10)},
          p
        )

      # dead = the queue gave up: the bubble shows it as failed (with the reason)
      s when s in ["failed", "dead"] ->
        touch(st, ev, cid(p), {"failed", p["reason"], 40}, p)

      "expired" ->
        touch(st, ev, cid(p), {"expired", p["reason"], 50}, p)

      # accepted, injected and delivered all mean the host took it
      s when s in ["sent", "injected", "delivered", "done"] ->
        touch(st, ev, cid(p), taken(p), p)

      _ ->
        st
    end
  end

  # v2: jcode injected it into turn `turn_id`: the agent has it in context, which is what `read` means
  defp taken(%{"state" => "delivered", "turn_id" => t}) when is_binary(t) and t != "", do: {"read", nil, 30}
  defp taken(_p), do: {"delivered", nil, 20}

  def command_expired(st, ev),
    do: touch(st, ev, cid(ev["payload"]), {"expired", ev["payload"]["reason"] || "expired", 50}, ev["payload"])

  # `how` says what the host did with the input: "failed", a wait ("held", "starting", "restarting",
  # "queued" behind a running turn) or taken (prompt, follow_up, steer, no_reply, sent)
  def input_delivered(st, ev) do
    p = ev["payload"]

    case p["how"] do
      "failed" ->
        touch(st, ev, cid(p), {"failed", p["reason"], 40}, p)

      how when how in ["held", "starting", "restarting"] ->
        touch(st, ev, cid(p), {"queued", how, Map.fetch!(@queued_reasons, how)}, p)

      "queued" ->
        touch(st, ev, cid(p), {"queued", nil, 10}, p)

      _ ->
        touch(st, ev, cid(p), {"delivered", nil, 20}, p)
    end
  end

  # input.received is the record of the message, published before its input.delivered: it opens the row
  # but proves nothing about delivery (the edge's "held"/"queued" follow it)
  def input_received(st, ev) do
    p = ev["payload"]
    touch(st, ev, cid(p), {"sending", nil, 0}, p)
  end

  def turn_started(st, ev) do
    p = ev["payload"]
    touch(st, ev, p["cmd_id"] || p["input_id"], {"read", nil, 30}, p)
  end

  defp cid(p), do: p["cmd_id"] || p["cmd"]

  defp touch(st, _ev, id, _outcome, _p) when id in [nil, ""], do: st

  defp touch(st, ev, id, {state, reason, rank} = outcome, p) do
    ts = ev["ts"]
    row = Db.get(st, @table, id)

    if row == nil do
      {st, _} =
        Db.insert_ignore(st, @table, %{
          "cmd_id" => id,
          "session" => p["node"] || p["target"],
          "topic" => ev["topic"],
          "state" => "sending",
          "rank" => 0
        })

      touch(st, ev, id, outcome, p)
    else
      change =
        %{"since" => min_ts(row["since"], ts), "attempts" => max(row["attempts"] || 0, p["attempt"] || 0)}
        |> put_if(row["session"] == nil and truthy?(p["node"] || p["target"]), "session", p["node"] || p["target"])
        |> put_if(state == "delivered", "delivered_at", min_ts(row["delivered_at"], ts))
        |> put_if(state == "read", "read_at", min_ts(row["read_at"], ts))

      # the winning (highest rank) event owns state and reason
      change =
        if rank > (row["rank"] || 0),
          do: Map.merge(change, %{"state" => state, "rank" => rank, "reason" => reason}),
          else: change

      Db.update(st, @table, id, change)
    end
  end

  defp put_if(m, true, k, v), do: Map.put(m, k, v)
  defp put_if(m, _, _k, _v), do: m

  defp min_ts(nil, ts), do: ts
  defp min_ts(a, nil), do: a
  defp min_ts(a, b), do: min(a, b)
end
