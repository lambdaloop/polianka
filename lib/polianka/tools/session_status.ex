defmodule Polianka.Tools.SessionStatus do
  @moduledoc """
  Port of children.ts computeStatus / statusPayload / refreshWork (C37, C38, C39).
  Pure: `s` is the session record (string keys), `rt` the live run facts:
    active, tools ([%{"name", "at" (ms)}], newest last), detail, override, dialogs ([%{"title"}]),
    blocking_asks ([%{"takeaway"}]), autonomy, waiting_for, last_takeaway, handoff_detail,
    waiting_on, agents/jobs (running subagent names).
  """

  @ended ~w(errored stopped paused complete)

  def compute(s, rt, now_ms \\ System.system_time(:millisecond)) do
    {st, d} = base(s, rt, now_ms)
    hd = rt["handoff_detail"]

    cond do
      s["completing"] && st == "working" -> {st, "completing after this turn"}
      hd && st not in @ended -> {st, hd}
      true -> {st, d}
    end
  end

  defp base(s, rt, now) do
    active = !!rt["active"]
    tools = rt["tools"] || []

    cond do
      s["status"] == "complete" ->
        {"complete", s["status_detail"] || s["outcome"] || "complete"}

      s["status"] == "paused" and s["status_reason"] == "settled" and not active ->
        {"idle", s["status_detail"] || "finished"}

      s["status"] in ~w(paused stopped errored claimed) and not active ->
        {s["status"], s["status_detail"]}

      active ->
        {"working", rt["override"] || working_detail(rt, tools, now)}

      s["status"] == "working" ->
        {"working", s["status_detail"] || "starting"}

      (rt["dialogs"] || []) != [] ->
        {"waiting_ask", "dialog: #{hd(rt["dialogs"])["title"]}"}

      (rt["blocking_asks"] || []) != [] ->
        {"waiting_ask", "waiting for Lili: #{hd(rt["blocking_asks"])["takeaway"]}"}

      rt["autonomy"] == "hold" ->
        {"idle", "on hold"}

      s["stopped_by"] ->
        {"idle", "stopped by Lili — continues when you message it"}

      true ->
        {"idle", rt["override"] || s["next_step"] || idle_detail(s, rt)}
    end
  end

  defp working_detail(rt, tools, now) do
    case List.last(tools) do
      nil -> rt["detail"] || "working"
      t -> "#{t["name"]} (#{elapsed(round((now - t["at"]) / 1000))})"
    end
  end

  defp idle_detail(s, rt) do
    cond do
      rt["waiting_for"] -> trunc("waiting for #{rt["waiting_for"]}: #{rt["last_takeaway"] || ""}", 120)
      rt["last_takeaway"] -> "done: #{rt["last_takeaway"]}"
      true -> s["status_detail"]
    end
  end

  defp elapsed(sec) when sec >= 60, do: "#{div(sec, 60)}m#{rem(sec, 60)}s"
  defp elapsed(sec), do: "#{sec}s"

  defp trunc(t, n), do: if(String.length(t) > n, do: String.slice(t, 0, n - 1) <> "…", else: t)

  @doc "session.status payload with the board fields (C38)."
  def payload(s, rt, now_ms \\ System.system_time(:millisecond)) do
    {st, d} = compute(s, rt, now_ms)

    %{
      "status" => st,
      "status_detail" => d,
      "status_reason" => s["status_reason"],
      "next_step" => s["next_step"],
      "context_tokens" => s["context_tokens"],
      "context_window" => s["context_window"],
      "cost_usd" => s["cost_usd"] || 0,
      "compactions" => s["compactions"] || 0,
      "pending_inputs_count" => length(s["pending_inputs"] || []),
      "model" => s["model"],
      "thinking" => s["thinking"],
      "sandbox_state" => get_in(s, ["sandbox", "state"]) || "off",
      "autonomy_effective" => rt["autonomy"],
      "report_takeaway" => s["report_takeaway"],
      "report_reason" => s["report_reason"],
      "report_at" => s["report_at"],
      "last_post_takeaway" => s["last_post_takeaway"],
      "last_post_at" => s["last_post_at"],
      "waiting_on" => rt["waiting_on"] || []
    }
  end

  @doc "Outstanding-work snapshot (C39): nil when unchanged or not tracked."
  def work(s, rt) do
    if s["status"] in ["paused", "complete", "completed", "stopped", "killed"] or s["kind"] == "process" do
      nil
    else
      w = %{
        "agents" => Enum.take(rt["agents"] || [], 12),
        "jobs" => Enum.take(rt["jobs"] || [], 12),
        "tool" => if(rt["active"], do: get_in(List.last(rt["tools"] || []) || %{}, ["name"]))
      }

      old = s["work"] || %{}
      if w == %{"agents" => old["agents"] || [], "jobs" => old["jobs"] || [], "tool" => old["tool"]}, do: nil, else: w
    end
  end
end
