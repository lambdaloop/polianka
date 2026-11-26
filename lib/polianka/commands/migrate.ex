defmodule Polianka.Commands.Migrate do
  @moduledoc """
  Plan for moving unfinished `hub_command` and `edge_cmd` rows into the command log: each row that is not
  finished becomes one `command.created` event (event id fixed by the command id, so a rerun is idempotent).
  Pure: `plan/1` takes `{kind, id, topic, data}` rows and returns the events and a count of skipped rows.
  """

  alias Polianka.EdgeLink.CmdLog

  @finished ["ok", "failed", "error", "dead", "expired", "applied", "done"]

  @spec plan([{String.t(), String.t(), String.t() | nil, map()}]) :: %{events: [map()], skipped: non_neg_integer()}
  def plan(rows) do
    {evs, skipped} =
      Enum.reduce(rows, {[], 0}, fn {kind, id, topic, d}, {acc, n} ->
        if d["status"] in @finished, do: {acc, n + 1}, else: {[event(kind, id, topic, d) | acc], n}
      end)

    %{events: Enum.reverse(evs), skipped: skipped}
  end

  defp event("hub_command", id, topic, d) do
    %{
      "id" => "mig-" <> id,
      "topic" => topic,
      "type" => "command.created",
      "node" => d["node"],
      "payload" => %{
        "cmd_id" => id,
        "op" => d["op"],
        "target" => d["node"],
        "actor" => d["actor"],
        "via" => d["via"],
        "cmd" => d
      }
    }
  end

  # an edge command goes to the hidden command topic of its edge, in the record shape CmdLog folds
  defp event(_edge_cmd, id, _topic, d) do
    rec = Map.merge(%{"id" => id, "status" => "pending"}, d)
    Map.put(CmdLog.created(rec), "topic", CmdLog.topic(rec["edge"]))
  end
end
