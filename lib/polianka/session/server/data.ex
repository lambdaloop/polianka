defmodule Polianka.Session.Server.Data do
  @moduledoc """
  The session gen_statem data. Every key the machine ever sets is a field here (no ad-hoc keys),
  so a hot load sees one shape and `code_change/4` has one list to migrate. The record is flat on
  purpose: the machine reads and writes these fields on every event and in a dozen modules, and a
  nested layout would add a copy per update without hiding anything.
  """
  # credo:disable-for-this-file Credo.Check.Warning.StructFieldAmount
  @enforce_keys [:id]
  defstruct vsn: 7, id: nil,
            home: nil, run: nil, cwd: nil, jcode_bin: nil, policy: %{}, git: "git", client: nil, conn: nil,
            jsid: nil, info: %{}, task: nil, subs: %{}, accept_q: :queue.new(), follow_ups: :queue.new(),
            pending_tools: nil, ask: nil, text: [], events: 0, turns: 0, daemon_fails: 0, why: nil,
            connect_ms: 120_000, owner_token: nil, topic: nil, link: Polianka.EdgeLink.Client, published: 0,
            dropped: 0, backoff_ms: 0, bg: MapSet.new(), swaps: 0, bin_check_ms: 5_000, role: nil, tool_ctx: nil,
            tool_tasks: %{}, adopted: false, sandbox: nil, tool_in: %{},
            # runtime fields (set by the event handlers; `nil`/empty until first used)
            adopt_checked: nil, adopt_req: nil, bg_names: %{}, boundary: nil, busy_wait: nil, clean_exit: false,
            committed_seq: :none, compact_failed: nil, compact_state: nil, compact_turn: nil, compacting: nil,
            compaction_seq: nil, compactions: 0, continuations: [], ctx_held: "", ctx_last: nil, daemon_epoch: nil,
            delta: "", dirty_resumed: nil, errored_attempts: 0, foreign_last: nil, foreign_turn: nil,
            foreign_turn_at: nil, gated: [], harness_branch: nil, harness_granted: [], held: nil, hist_req: nil,
            hist_seen: nil, hist_too_big: nil, inflight: [], interrupted: nil, jcalls: %{}, jcode_seq: nil,
            last_human: nil, last_outcome: nil, last_settled_at: nil, last_status: nil, model_seen: nil, name: nil,
            next_attempt_at: nil, on_hold: nil, own_sent: [], quiet: nil, relaunch: nil, resume_waiters: [],
            resumed_from_error: nil, retried: nil, save_pending: nil, save_req: nil, saved_jsid: nil, seen_cmds: [],
            seen_seq: nil, send_now_at: nil, sent_reqs: %{}, sink_backlog: nil, sink_wait: nil, stalled: false,
            status_boot: nil, status_seq: 0, steers: [], stop_by: nil, stop_mark: nil, thinking: [], thinking_n: 0,
            tools_req_cfg: nil, tools_req_id: nil, turn: nil, turn_actor: nil, turn_seq: 0

  @type t :: %__MODULE__{vsn: pos_integer(), id: String.t() | nil, turns: non_neg_integer(), events: non_neg_integer()}
end
