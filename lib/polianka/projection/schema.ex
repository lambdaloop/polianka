defmodule Polianka.Projection.Schema do
  @moduledoc "Read tables mirrored from the Python hub (generated from var/import/hub.db PRAGMA table_info). JSON columns hold decoded terms."

  @tables %{
    "asks" => %{
      pk: ["id"],
      cols: [
        "id",
        "node",
        "session",
        "topic",
        "kind",
        "takeaway",
        "body",
        "evidence",
        "options",
        "recommended",
        "allow_free_text",
        "blocking",
        "irreversible_class",
        "meanwhile",
        "auto_assume",
        "supersedes",
        "grp",
        "gate",
        "presence_at_creation",
        "warning",
        "grant_ref",
        "status",
        "cancel_reason",
        "delivered_at",
        "answer",
        "created_at",
        "closed_at",
        "access",
        "questions",
        "signals",
        "allow_partial"
      ],
      defaults: %{
        "evidence" => [],
        "options" => [],
        "allow_free_text" => 1,
        "blocking" => 1,
        "auto_assume" => 1,
        "status" => "open",
        "allow_partial" => 0
      }
    },
    "attachments" => %{
      pk: ["post", "idx"],
      cols: ["post", "idx", "blob", "local_path", "kind", "mime", "bytes", "caption", "preview_blob", "meta"],
      defaults: %{"meta" => %{}}
    },
    "audit_rows" => %{
      pk: ["event_rowid"],
      cols: ["event_rowid", "topic", "node", "ts", "kind", "actor", "takeaway", "why", "undo", "undone_by"],
      defaults: %{}
    },
    "blob_refs" => %{pk: ["blob", "ref_type", "ref_id"], cols: ["blob", "ref_type", "ref_id"], defaults: %{}},
    "build_gates" => %{
      pk: ["node", "gate_type", "ref"],
      cols: [
        "topic",
        "node",
        "gate_type",
        "ref",
        "state",
        "spec_path",
        "spec_sha",
        "diff_sha",
        "commit",
        "by",
        "last_op",
        "why",
        "history",
        "created_at",
        "updated_at"
      ],
      defaults: %{"history" => []}
    },
    "cost_daily" => %{pk: ["day", "node"], cols: ["day", "node", "topic", "delta_usd"], defaults: %{"delta_usd" => 0}},
    "cost_samples" => %{
      pk: ["node", "ts"],
      cols: ["node", "topic", "ts", "cost_usd", "cost_by_model", "cost_by_purpose", "tokens"],
      defaults: %{}
    },
    "drift_flags" => %{
      pk: ["id"],
      cols: [
        "id",
        "node",
        "topic",
        "severity",
        "by",
        "reason",
        "detail",
        "since",
        "heuristics",
        "state",
        "opened_at",
        "cleared_at",
        "cleared_reason",
        "event_rowid"
      ],
      defaults: %{"state" => "open"}
    },
    "grants" => %{
      pk: ["policy_id"],
      cols: [
        "policy_id",
        "topic",
        "d12_class",
        "scope",
        "expires_at",
        "max_uses",
        "uses",
        "last_used_at",
        "state",
        "created_at",
        "created_by",
        "verbatim",
        "note",
        "grant_id",
        "via",
        "ask",
        "node",
        "allows",
        "grant_when",
        "nodes",
        "revoked_at",
        "revoked_via"
      ],
      defaults: %{"uses" => 0}
    },
    "inbox_items" => %{
      pk: ["id"],
      cols: [
        "id",
        "topic",
        "node",
        "source_type",
        "source_id",
        "source_event",
        "subkind",
        "takeaway",
        "floor_priority",
        "protected_now",
        "score",
        "default_reason",
        "why",
        "priority",
        "moved_from",
        "moved_why",
        "reason",
        "suggested",
        "group_key",
        "triaged_by",
        "triaged_at",
        "rank_version",
        "state",
        "resolved_by",
        "resolved_reason",
        "resolved_at",
        "created_at",
        "updated_at",
        "closed_at"
      ],
      defaults: %{"protected_now" => 0, "score" => 0, "triaged_by" => "rules", "state" => "open"}
    },
    "intents" => %{
      pk: ["id"],
      cols: [
        "id",
        "topic",
        "node",
        "action",
        "auto",
        "summary",
        "cmd",
        "began_at",
        "ended_at",
        "outcome",
        "verdict",
        "extracted",
        "watch",
        "outputs",
        "by",
        "note",
        "details"
      ],
      defaults: %{}
    },
    "ledger_entries" => %{
      pk: ["id"],
      cols: [
        "id",
        "topic",
        "type",
        "text",
        "body",
        "ts",
        "by_kind",
        "by_node",
        "via",
        "human_owned",
        "pinned",
        "tags",
        "links",
        "thread",
        "scope",
        "supersedes",
        "status",
        "superseded_by",
        "fields",
        "capture",
        "role",
        "why",
        "qid",
        "source",
        "supersede_reason",
        "event_id",
        "event_rowid",
        "updated_at"
      ],
      defaults: %{}
    },
    "ledger_status_log" => %{
      pk: [],
      cols: ["target", "op", "ts", "by_kind", "via", "note", "data", "event_id", "event_rowid"],
      defaults: %{}
    },
    "posts" => %{
      pk: ["id"],
      cols: [
        "id",
        "node",
        "topic",
        "event_rowid",
        "takeaway",
        "text",
        "level",
        "links",
        "result_id",
        "studio",
        "created_at"
      ],
      defaults: %{"level" => "fyi", "links" => %{}}
    },
    "proposals" => %{
      pk: ["id"],
      cols: [
        "id",
        "topic",
        "node",
        "kind",
        "body",
        "state",
        "outcome",
        "target",
        "note",
        "takeaway",
        "created_at",
        "resolved_at",
        "event_rowid",
        "name",
        "version",
        "current_sha",
        "versions",
        "ask",
        "revising",
        "revising_at"
      ],
      defaults: %{"revising" => 0}
    },
    "quiet_reports" => %{pk: ["session", "at"], cols: ["session", "at", "event_id"], defaults: %{}},
    "quiet_turns" => %{pk: ["node", "ended_at"], cols: ["node", "started_at", "ended_at", "event_rowid"], defaults: %{}},
    "report_blocks" => %{
      pk: ["session", "block_id"],
      cols: ["session", "block_id", "kind", "body", "rev", "pos"],
      defaults: %{}
    },
    "report_metrics" => %{
      pk: ["id"],
      cols: ["id", "node", "rev", "visible_ms", "more_open", "evidence_open", "height", "at", "pop_open"],
      defaults: %{"pop_open" => 0}
    },
    "report_revisions" => %{
      pk: ["session", "rev"],
      cols: ["session", "rev", "ops", "diff_line", "changed", "note", "report", "at", "event_rowid"],
      defaults: %{}
    },
    "report_snapshots" => %{
      pk: ["session", "rev"],
      cols: ["session", "rev", "report_json", "at", "event_rowid"],
      defaults: %{}
    },
    "reports" => %{
      pk: ["session"],
      cols: ["session", "topic", "rev", "variant", "title", "subtitle", "result", "report", "updated_at", "event_rowid"],
      defaults: %{}
    },
    "result_reviews" => %{
      pk: ["event_id"],
      cols: ["event_id", "result", "by", "verdict", "status_after", "note", "report_post", "at", "fact", "event_rowid"],
      defaults: %{}
    },
    "results" => %{
      pk: ["id"],
      cols: [
        "id",
        "post",
        "node",
        "topic",
        "claim",
        "key",
        "status",
        "series",
        "metrics",
        "confidence",
        "provenance",
        "supersedes",
        "superseded_by",
        "review",
        "reviews",
        "review_requests",
        "thread",
        "created_at",
        "updated_at",
        "accepted_fact",
        "claim_id",
        "detail"
      ],
      defaults: %{"key" => 0, "metrics" => %{}, "reviews" => [], "review_requests" => [], "detail" => %{}}
    },
    "sessions" => %{
      pk: ["id"],
      cols: [
        "id",
        "topic",
        "parent",
        "name",
        "title",
        "depth",
        "is_root",
        "kind",
        "model",
        "thinking",
        "mode",
        "role",
        "effort",
        "format",
        "write_roots",
        "sandbox",
        "sandbox_state",
        "gate",
        "plan_ref",
        "autonomy",
        "autonomy_effective",
        "process_target",
        "status",
        "status_detail",
        "status_reason",
        "next_step",
        "pending_inputs_count",
        "claimed_by",
        "claim",
        "context_tokens",
        "compactions",
        "cost_usd",
        "cost_base_usd",
        "session_file",
        "scratch_dir",
        "process",
        "prompt",
        "last_turn_outcome",
        "last_turn_at",
        "last_activity_at",
        "task_card_ref",
        "task_excerpt",
        "thread",
        "rollup_status",
        "rollup_cost",
        "attention",
        "created_at",
        "updated_at",
        "cost_by_model",
        "cost_by_purpose",
        "tokens",
        "access",
        "settings",
        "completed_at",
        "completed_by",
        "outcome",
        "archived_at",
        "effective_access",
        "waiting_on",
        "harness",
        "context_window",
        "declared_done_at"
      ],
      defaults: %{
        "title" => "",
        "is_root" => 0,
        "kind" => "pi",
        "model" => "",
        "thinking" => "",
        "write_roots" => [],
        "autonomy_effective" => "assume",
        "status" => "idle",
        "pending_inputs_count" => 0,
        "compactions" => 0,
        "cost_usd" => 0,
        "cost_base_usd" => 0,
        "rollup_status" => "idle",
        "rollup_cost" => 0,
        "attention" => 0
      }
    },
    "status_intervals" => %{
      pk: ["node", "started_at"],
      cols: ["node", "status", "started_at", "ended_at", "waiting_on_human"],
      defaults: %{"waiting_on_human" => 0}
    },
    "studio_versions" => %{
      pk: ["node", "set", "v"],
      cols: [
        "topic",
        "node",
        "set",
        "v",
        "post",
        "path",
        "files",
        "state",
        "commit",
        "picked_at",
        "note",
        "posted_at",
        "updated_at"
      ],
      defaults: %{}
    },
    "subagent_messages" => %{
      pk: ["node", "subagent", "entry_id"],
      cols: ["node", "subagent", "entry_id", "dir", "from_name", "to_name", "text", "truncated", "ts", "event_rowid"],
      defaults: %{"text" => "", "truncated" => 0}
    },
    "subagents" => %{
      pk: ["node", "id"],
      cols: [
        "node",
        "id",
        "kind",
        "parent",
        "name",
        "task",
        "model",
        "thinking",
        "depth",
        "status",
        "reason",
        "started_at",
        "ended_at",
        "last_activity_at",
        "activity",
        "cost_usd",
        "tokens",
        "turns",
        "msgs_in",
        "msgs_out",
        "session_file",
        "command",
        "log_path",
        "last_line",
        "exit_code",
        "deleted",
        "at",
        "first_seen",
        "topic",
        "event_rowid"
      ],
      defaults: %{
        "kind" => "agent",
        "depth" => 1,
        "cost_usd" => 0,
        "tokens" => 0,
        "turns" => 0,
        "msgs_in" => 0,
        "msgs_out" => 0,
        "deleted" => 0
      }
    },
    "topic_ingest" => %{
      pk: ["topic"],
      cols: ["topic", "contiguous_high", "max_seen", "gaps", "last_event_at"],
      defaults: %{"contiguous_high" => 0, "max_seen" => 0, "gaps" => []}
    },
    "topics" => %{
      pk: ["id"],
      cols: [
        "id",
        "name",
        "title",
        "host",
        "folder",
        "root_session",
        "online",
        "generation",
        "settings",
        "capabilities",
        "offline_reason",
        "last_hello_at",
        "last_event_at",
        "presence",
        "cost_usd",
        "rollup_status",
        "attention",
        "archived",
        "created_at",
        "updated_at",
        "ext_release",
        "root_mode",
        "ext_stale_since"
      ],
      defaults: %{
        "online" => 0,
        "settings" => %{},
        "capabilities" => [],
        "cost_usd" => 0,
        "rollup_status" => "idle",
        "attention" => 0,
        "archived" => 0
      }
    },
    "ui_dialogs" => %{
      pk: ["dialog_id"],
      cols: [
        "dialog_id",
        "node",
        "topic",
        "gen",
        "method",
        "title",
        "payload",
        "remote_answerable",
        "status",
        "closed_via",
        "created_at",
        "expires_at",
        "closed_at"
      ],
      defaults: %{"status" => "open"}
    },
    "watch_events" => %{
      pk: ["event_id"],
      cols: ["event_id", "watch", "ts", "kind", "pct", "eta", "digest", "event_rowid"],
      defaults: %{}
    },
    "watch_wakes" => %{
      pk: ["id"],
      cols: ["id", "topic", "watch", "owner", "kind", "digest", "state", "at", "done_at"],
      defaults: %{"state" => "queued"}
    },
    "watch_guards" => %{
      pk: ["topic", "grp"],
      cols: ["topic", "grp", "state", "failures", "threshold", "tripped_at", "reset_at", "why"],
      defaults: %{}
    },
    "commands" => %{
      pk: ["id"],
      cols: ["id", "topic", "op", "target", "actor", "via", "state", "reason", "created_at", "updated_at"],
      defaults: %{"state" => "queued"}
    },
    "message_status" => %{
      pk: ["cmd_id"],
      cols: ["cmd_id", "session", "topic", "state", "rank", "since", "attempts", "reason", "delivered_at", "read_at"],
      defaults: %{"state" => "sending", "rank" => 0, "attempts" => 0}
    },
    "watches" => %{
      pk: ["id"],
      cols: [
        "id",
        "topic",
        "owner",
        "name",
        "title",
        "spec",
        "state",
        "guard",
        "pct",
        "eta",
        "last_check_at",
        "next_check_at",
        "last_kind",
        "last_digest",
        "alerts",
        "created_at",
        "ended_at",
        "updated_at",
        "process_node",
        "owner_history",
        "sandboxed",
        "intent",
        "end_reason",
        "held",
        "checkpoint"
      ],
      defaults: %{}
    },
    "worktrees" => %{
      pk: ["topic", "name"],
      cols: [
        "topic",
        "name",
        "node",
        "path",
        "branch",
        "base_commit",
        "purpose",
        "state",
        "last_commit_sha",
        "dirty",
        "diff_lines",
        "diff_files",
        "created_at",
        "updated_at"
      ],
      defaults: %{}
    },
    "grill_drafts" => %{pk: ["ask_id"], cols: ["ask_id", "pos", "answers_json", "updated_at"], defaults: %{"pos" => 0}},
    "feedback" => %{
      pk: ["id"],
      cols: ["id", "topic", "node", "ref", "kind", "version", "text", "cmd", "sent_at"],
      defaults: %{}
    },
    "report_seen" => %{pk: ["node", "by"], cols: ["node", "by", "rev", "at"], defaults: %{"by" => "human"}},
    # the table view's session card (Polianka.Projection.Cards): brief, approach, picture, choices, related
    "session_cards" => %{
      pk: ["sid"],
      cols: [
        "sid",
        "topic",
        "brief",
        "briefs",
        "approach",
        "switches",
        "picture",
        "pictures",
        "choices",
        "related",
        "updated_at"
      ],
      defaults: %{
        "briefs" => [],
        "approach" => %{},
        "switches" => [],
        "pictures" => [],
        "choices" => [],
        "related" => []
      }
    },
    "session_names" => %{
      pk: ["sid"],
      cols: ["sid", "topic", "name", "old_names", "history", "updated_at"],
      defaults: %{"old_names" => [], "history" => []}
    }
  }

  def tables, do: Map.keys(@tables)
  def table(t), do: Map.fetch!(@tables, t)
  def pk(t), do: table(t).pk
  def cols(t), do: table(t).cols

  @doc "A fresh row: every column nil except SQL defaults, then the given values."
  def new_row(t, vals) do
    %{cols: cols, defaults: d} = table(t)
    cols |> Map.new(&{&1, Map.get(d, &1)}) |> Map.merge(vals)
  end
end
