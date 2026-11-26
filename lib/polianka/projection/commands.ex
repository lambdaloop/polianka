defmodule Polianka.Projection.Commands do
  @moduledoc """
  Reducer for the `commands` table: one row per command, state only moves forward.
  `command.created` opens a row, `input.delivered` / `input.received` (with cmd_id) and `command.result`
  advance it. A late `queued`/`restarting`/`starting`/`held` never undoes `injected`/`delivered`.
  """
  import Polianka.Projection.Util
  alias Polianka.Projection.Db

  @rank %{
    "queued" => 0,
    "starting" => 1,
    "restarting" => 1,
    "held" => 1,
    "sent" => 2,
    "injected" => 3,
    "delivered" => 3,
    "done" => 4,
    "failed" => 4,
    "dead" => 4,
    "expired" => 4,
    "cancelled" => 4
  }

  def rank(state), do: Map.get(@rank, state, 0)

  def command_created(st, ev) do
    p = ev["payload"]

    if truthy?(p["cmd_id"]) do
      st = retried(st, ev, p)

      {st, _} =
        Db.insert_ignore(st, "commands", %{
          "id" => p["cmd_id"],
          "topic" => ev["topic"],
          "op" => p["op"],
          "target" => p["target"],
          "actor" => p["actor"],
          "via" => p["via"],
          "state" => "queued",
          "created_at" => ev["ts"],
          "updated_at" => ev["ts"]
        })

      st
    else
      st
    end
  end

  # a retry of the same command id (attempt > 1) puts a failed row back to queued
  defp retried(st, ev, p) do
    attempt = Polianka.Commands.Shadow.attempt(p["cmd"] || %{})

    case attempt > 1 && Db.get(st, "commands", p["cmd_id"]) do
      %{"state" => s} when s in ["failed", "dead", "expired"] ->
        Db.update(st, "commands", p["cmd_id"], %{"state" => "queued", "reason" => nil, "updated_at" => ev["ts"]})

      _ ->
        st
    end
  end

  def command_result(st, ev) do
    p = ev["payload"]
    advance(st, ev, p["cmd_id"], p["state"], p["reason"])
  end

  def input_delivered(st, ev), do: advance(st, ev, ev["payload"]["cmd_id"] || ev["payload"]["cmd"], "delivered", nil)

  def input_received(st, ev) do
    p = ev["payload"]
    if p["kind"] in [nil, "user"], do: advance(st, ev, p["cmd_id"] || p["cmd"], "injected", nil), else: st
  end

  defp advance(st, _ev, id, _state, _r) when id in [nil, ""], do: st
  defp advance(st, _ev, _id, nil, _r), do: st

  defp advance(st, ev, id, state, reason) do
    case Db.get(st, "commands", id) do
      nil ->
        st

      row ->
        if rank(state) > rank(row["state"]) do
          Db.update(st, "commands", id, %{"state" => state, "reason" => reason, "updated_at" => ev["ts"]})
        else
          st
        end
    end
  end
end
