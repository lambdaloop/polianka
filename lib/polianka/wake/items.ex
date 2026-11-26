defmodule Polianka.Wake.Items do
  @moduledoc """
  Manager wake-queue items (`Polianka.Root.MgrQueue` shape: `key kind at needs line item`) for the
  things that wake the manager in TS (children.ts `wakeClass` / root.ts `queueWake`), pure.
  `nil` = nothing to queue (the caller drops the session's earlier report: keep-last).
  """
  alias Polianka.Root.Text

  @doc """
  A child report (`session name reason takeaway next retrying`). Needs the manager when blocked,
  errored for good, aborted, or `next: manager`; a done report without that is information only
  (returned with needs false only when `fyi: true`, else nil). An errored report being auto-resumed is nil.
  """
  def report(r, now, opts \\ []) do
    reason = r["reason"]
    needs = reason in ["blocked", "errored", "aborted"] or r["next"] == "manager"

    cond do
      r["retrying"] == true and reason == "errored" ->
        nil

      needs or opts[:fyi] ->
        sid = r["session"]
        name = r["name"] || sid || "a session"
        tk = String.replace(to_string(r["takeaway"] || ""), ~r/\s+/u, " ")
        nxt = if r["next"] == "manager", do: " (next: manager)", else: ""

        %{
          "key" => "report:#{sid}",
          "kind" => "report",
          "needs" => needs,
          "at" => Text.iso(now),
          "line" => "#{name} #{reason}#{nxt}: #{tk}",
          "item" => Map.put_new(r, "name", name)
        }

      true ->
        nil
    end
  end

  @doc """
  A child's turn end (`outcome` errored | aborted, `error`, `name`) with the auto-resume plan.
  Errored while an auto-resume is scheduled -> nil (hub-only); errored for good or aborted -> needs.
  An abort Lili asked for (`stopped_by`) is not the manager's business.
  """
  def turn_end(sid, t, plan, now) do
    retrying = is_map(plan) and plan["auto_retrying"] == true

    case t["outcome"] do
      "errored" when retrying ->
        nil

      o when o in ["errored", "aborted"] ->
        if o == "aborted" and t["stopped_by"] do
          nil
        else
          tk =
            if o == "errored",
              do: "turn failed: #{t["error"] || "no reason recorded"}",
              else: t["last_text"] || "turn aborted"

          report(%{"session" => sid, "name" => t["name"], "reason" => o, "takeaway" => tk}, now)
        end

      _ ->
        nil
    end
  end

  @doc "An action outcome (`id name status summary`): failed/not run needs the manager; succeeded is information."
  def action(a, now) do
    st = to_string(a["status"] || a["outcome"] || "done")
    needs = st in ["failed", "error", "errored", "not_run", "cancelled", "timeout"] or a["needs"] == true

    %{
      "key" => "action:#{a["id"] || a["name"]}",
      "kind" => "action",
      "needs" => needs,
      "at" => Text.iso(now),
      "line" => "action #{a["name"] || a["id"]} #{st}#{if s = a["summary"], do: ": " <> to_string(s), else: ""}",
      "item" => a
    }
  end
end
