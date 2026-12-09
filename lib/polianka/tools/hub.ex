defmodule Polianka.Tools.Hub do
  @moduledoc """
  Per-tool event builders for `Polianka.Topic.Tools`, ported from the TS runtime
  handlers (`ext/src/runtime/root.ts` toolHub*, `asks.ts`, `ledger/ledger.ts`,
  `watch/watches.ts`, `runtime/children.ts`, `runtime/reports.ts`).

  `build(tool, args, ctx)` is pure: it returns `{:ok, events, %{"text", "details"}}` or
  `{:error, msg}`. Every id and timestamp comes from `ctx` (derived from the req_id), so
  the same frame always builds the same events and reply.

  Tools whose work is a side effect outside the event log (worktrees, git, process
  launch and kill, studio/spec/fix files, delegation, cycles) are answered by the edge
  (`Polianka.Tools` `:worktree`/`:spawn` callbacks, L2a/L2c) and return an error here.
  """
  alias Polianka.Boundary.ToolCall

  alias Polianka.Tools.Hub.{
    AccessRequests,
    Asks,
    Cards,
    Delegation,
    Ledger,
    Lifecycle,
    ReportTool,
    Send,
    Spawn,
    WatchIntent
  }

  @edge_only ~w(hub_worktree hub_git hub_spec hub_fix hub_studio hub_treevee hub_cycle
    hub_action hub_action_cancel hub_idea hub_thread propose_skill hub_run_approved)

  @doc "Builds the events and reply of one hub tool call (the family modules under `Polianka.Tools.Hub`)."
  def build(tool, _args, _ctx) when tool in @edge_only,
    do: {:error, "#{tool}: handled on the edge (Polianka.Tools callbacks), not by core"}

  def build("hub_post", a, ctx), do: Ledger.hub_post(a, ctx)
  def build("hub_result", a, ctx), do: Ledger.hub_result(a, ctx)
  def build("hub_status", %ToolCall.HubStatus{} = a, ctx), do: Ledger.hub_status(a, ctx)
  def build("hub_ask", a, ctx), do: Asks.hub_ask(a, ctx)
  def build("hub_ask_cancel", a, ctx), do: Asks.hub_ask_cancel(a, ctx)
  def build("hub_spawn", a, ctx), do: Spawn.hub_spawn(a, ctx)
  def build("hub_access_request", a, ctx), do: AccessRequests.hub_access_request(a, ctx)
  def build("hub_propose_roots", a, ctx), do: AccessRequests.hub_propose_roots(a, ctx)
  def build("hub_request_topic_access", a, ctx), do: AccessRequests.hub_request_topic_access(a, ctx)
  def build("hub_send", %ToolCall.HubSend{} = a, ctx), do: Send.hub_send(a, ctx)
  def build("contact_parent", %ToolCall.ContactParent{} = a, ctx), do: Send.contact_parent(a, ctx)
  def build("hub_kill", a, ctx), do: Lifecycle.hub_kill(a, ctx)

  def build("hub_session", %{"op" => op} = a, ctx) when op in ["rename", "undo_rename"],
    do: Lifecycle.hub_rename(a, ctx)

  def build("hub_session", a, ctx), do: Lifecycle.hub_session(a, ctx)
  def build("hub_handoff", a, ctx), do: Lifecycle.hub_handoff(a, ctx)
  def build("hub_delegate", a, ctx), do: Delegation.hub_delegate(a, ctx)
  def build("hub_approve", a, ctx), do: Delegation.hub_approve(a, ctx)
  def build("hub_suggest", a, ctx), do: Ledger.hub_suggest(a, ctx)
  def build("ledger_append", a, ctx), do: Ledger.ledger_append(a, ctx)
  def build("ledger_supersede", a, ctx), do: Ledger.ledger_supersede(a, ctx)
  def build("hub_rule", a, ctx), do: Ledger.hub_rule(a, ctx)
  def build("ledger_query", a, ctx), do: Ledger.ledger_query(a, ctx)
  def build("report_update", %ToolCall.ReportUpdate{} = a, ctx), do: ReportTool.report_update(a, ctx)
  def build("hub_result_update", a, ctx), do: Ledger.hub_result_update(a, ctx)
  def build("hub_results", a, ctx), do: Ledger.hub_results(a, ctx)
  def build("hub_list", a, ctx), do: Lifecycle.hub_list(a, ctx)
  def build("hub_view_cookie", a, ctx), do: Lifecycle.hub_view_cookie(a, ctx)
  def build("hub_access", a, ctx), do: AccessRequests.hub_access(a, ctx)
  def build("hub_brief", a, ctx), do: Cards.hub_brief(a, ctx)
  def build("hub_approach", a, ctx), do: Cards.hub_approach(a, ctx)
  def build("hub_picture", a, ctx), do: Cards.hub_picture(a, ctx)
  def build("hub_choice", a, ctx), do: Cards.hub_choice(a, ctx)

  def build(tool, a, ctx) when tool in ~w(hub_watch hub_unwatch hub_watches intent_begin intent_end),
    do: WatchIntent.build(tool, a, ctx)

  def build(tool, _a, _ctx), do: {:error, "unknown tool #{tool}"}

  defdelegate ctx(arg1, arg2, arg3), to: Polianka.Tools.Hub.Common
  defdelegate ulid_ts(arg1), to: Polianka.Tools.Hub.Common
  defdelegate child_spawn_refused(), to: Polianka.Tools.Hub.Common
  defdelegate wake_for_delegated_card(arg1, arg2, arg3, arg4), to: Polianka.Tools.Hub.Delegation
  defdelegate await_ack(arg1, arg2, arg3), to: Polianka.Tools.Hub.EdgeIo
  defdelegate session_report(arg1, arg2, arg3, arg4, arg5, arg6, arg7), to: Polianka.Tools.Hub.SessionReports
  defdelegate answer_start_card(arg1, arg2, arg3, arg4, arg5), to: Polianka.Tools.Hub.Spawn
  defdelegate resume_ack_ms(), to: Polianka.Tools.Hub.EdgeIo
  defdelegate start_card_followups(arg1, arg2, arg3), to: Polianka.Tools.Hub.Spawn
  defdelegate ledger_refresh_text(arg1, arg2), to: Polianka.Tools.Hub.SessionReports
  defdelegate access_answered(arg1, arg2, arg3, arg4, arg5), to: Polianka.Tools.Hub.AccessRequests
  defdelegate task_paths(arg1), to: Polianka.Tools.Hub.Delegation
  defdelegate live_jobs(arg1), to: Polianka.Tools.Hub.ReportTool
  defdelegate merge_access(arg1, arg2), to: Polianka.Tools.Hub.AccessRequests
  defdelegate access_answer(arg1, arg2), to: Polianka.Tools.Hub.AccessRequests
  defdelegate ledger_refresh(arg1, arg2, arg3, arg4), to: Polianka.Tools.Hub.SessionReports
  defdelegate edge_core(arg1 \\ nil), to: Polianka.Tools.Hub.EdgeIo
  defdelegate close_cancelled_proposals(arg1, arg2), to: Polianka.Tools.Hub.Spawn
  defdelegate wake_text(arg1), to: Polianka.Tools.Hub.Delegation
  defdelegate spawn_harness(arg1, arg2), to: Polianka.Tools.Hub.Spawn
  defdelegate dependents(arg1, arg2, arg3), to: Polianka.Tools.Hub.SessionReports
  defdelegate derive_report(arg1, arg2, arg3, arg4), to: Polianka.Tools.Hub.SessionReports
  defdelegate io(arg1, arg2, arg3, arg4 \\ nil), to: Polianka.Tools.Hub.EdgeIo
end
