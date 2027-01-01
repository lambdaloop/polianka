//! Shared context-suite plumbing: the `recall` tool wrapper and the view
//! builder that both `recall` and `fold` use to read live fold state.

use super::recall::{self, RecallBoundary, RecallView};
use super::{Tool, ToolContext, ToolOutput, WeakRegistry};
use anyhow::Result;
use async_trait::async_trait;
use serde_json::{json, Value};

/// Tokens kept verbatim at the tail of the transcript (never foldable).
pub const FOLD_KEEP_TAIL_TOKENS: usize = 64_000;
/// Candidate preview limit shown by `recall(status)` and fold errors.
pub const CONTEXT_CANDIDATE_PREVIEW: usize = 20;

fn manager_for(
    registry: &WeakRegistry,
    session_id: &str,
) -> Result<std::sync::Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>> {
    crate::compaction::live_session::resolve(session_id)
        .or_else(|| registry.upgrade().map(|r| r.compaction()))
        .ok_or_else(|| anyhow::anyhow!("This tool is no longer attached to a live session"))
}

pub struct RecallTool {
    registry: WeakRegistry,
}

impl RecallTool {
    pub fn new(registry: WeakRegistry) -> Self {
        Self { registry }
    }
}

#[async_trait]
impl Tool for RecallTool {
    fn name(&self) -> &str {
        "recall"
    }

    fn concurrency_safety(&self) -> jcode_tool_core::ConcurrencySafety {
        jcode_tool_core::ConcurrencySafety::Parallel
    }

    fn background_policy(&self) -> jcode_tool_core::BackgroundPolicy {
        jcode_tool_core::BackgroundPolicy::Never
    }

    fn description(&self) -> &str {
        recall::DESCRIPTION
    }

    fn parameters_schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "intent": { "type": "string" },
                "action": {
                    "type": "string",
                    "enum": ["status", "search", "read"],
                    "description": "What to do. Inferred from refs/turns (read), query (search), or neither (status)."
                },
                "query": {
                    "type": "string",
                    "description": "Search terms (OR matched, ranked) for action=search."
                },
                "regex": {
                    "type": "boolean",
                    "description": "Treat query as a regular expression when safe."
                },
                "scope": {
                    "type": "string",
                    "enum": ["current", "past", "all"],
                    "description": "current (default) searches this session; past/all search earlier sessions."
                },
                "region": {
                    "type": "string",
                    "enum": ["all", "folded", "active"],
                    "description": "Restrict search hits by whether the message is inside an active fold."
                },
                "role": {
                    "type": "string",
                    "enum": ["user", "assistant"],
                    "description": "Restrict search hits to one message role."
                },
                "refs": {
                    "type": "array",
                    "items": { "type": "string" },
                    "description": "Message refs or ranges to read: [\"m00040\", \"m00045..m00092\"], \"f12\" for a fold."
                },
                "turns": {
                    "type": "object",
                    "properties": {
                        "start": { "type": "integer" },
                        "end": { "type": "integer" }
                    },
                    "description": "Legacy zero-based, end-exclusive message range."
                },
                "budget_tokens": {
                    "type": "integer",
                    "description": "Read budget in tokens (default 4000, max 12000)."
                },
                "cursor": {
                    "type": "string",
                    "description": "Opaque continuation cursor from a previous page."
                },
                "limit": {
                    "type": "integer",
                    "description": "Search hits per page (default 10, max 50)."
                },
                "include_tools": {
                    "type": "boolean",
                    "description": "Also index tool arguments in search."
                },
                "stats": {
                    "type": "boolean",
                    "description": "Legacy alias for action=status."
                },
                "working_dir": {
                    "type": "string",
                    "description": "scope=past|all: restrict sessions to this working directory."
                },
                "include_current": {
                    "type": "boolean",
                    "description": "scope=past|all: include the active session (default false for past, true for all)."
                },
                "include_system": {
                    "type": "boolean",
                    "description": "scope=past|all: include system and display messages."
                },
                "max_per_session": {
                    "type": "integer",
                    "description": "scope=past|all: max hits per session (default 1, max 20)."
                },
                "source": {
                    "type": "string",
                    "description": "scope=past|all: source filter (jcode, claude, codex, pi, opencode, cursor, all)."
                },
                "after": {
                    "type": "string",
                    "description": "scope=past|all: only sessions updated at or after this date/time."
                },
                "before": {
                    "type": "string",
                    "description": "scope=past|all: only sessions updated at or before this date/time."
                },
                "exhaustive": {
                    "type": "boolean",
                    "description": "scope=past|all: scan every session instead of the recent index."
                },
                "filters": {
                    "type": "object",
                    "properties": {
                        "limit": { "type": "integer" },
                        "role": { "type": "string" },
                        "source": { "type": "string" },
                        "provider": { "type": "string" },
                        "model": { "type": "string" },
                        "include_current": { "type": "boolean" },
                        "include_system": { "type": "boolean" },
                        "include_tools": { "type": "boolean" },
                        "max_per_session": { "type": "integer" }
                    },
                    "description": "scope=past|all: legacy session_search filters map (merged into the other fields)."
                }
            },
            "required": ["intent"]
        })
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let manager = manager_for(&self.registry, &ctx.session_id)?;
        let guard = manager.read().await;

        // Aliases (`session_search`, `conversation_search`) resolve to this tool
        // in `jcode_tool_types::resolve_tool_name`, so recover the original tool
        // name from the pending tool_use block to shim legacy arguments.
        let mut original_name = None;
        if !ctx.tool_call_id.is_empty() {
            'scan: for message in guard.history() {
                for block in message.content.iter() {
                    if let crate::message::ContentBlock::ToolUse { id, name, .. } = block
                        && id == &ctx.tool_call_id
                    {
                        original_name = Some(name.clone());
                        break 'scan;
                    }
                }
            }
        }
        let input = match original_name.as_deref() {
            Some(name) => recall::shim_legacy_tool_input(name, input),
            None => input,
        };

        let parsed = recall::parse_input(&input).map_err(|e| anyhow::anyhow!(e))?;
        if parsed.scope != "current" && parsed.action == recall::RecallAction::Search {
            let session_id = ctx.session_id.clone();
            let output = tokio::task::spawn_blocking(move || {
                recall::execute_past_search(&input, &session_id)
            })
            .await
            .map_err(|e| anyhow::anyhow!("past-session search task failed: {e}"))?
            .map_err(|e| anyhow::anyhow!(e))?;
            return Ok(ToolOutput::new(output));
        }

        let snapshot = guard.context_snapshot();
        let candidates = guard.current_candidates(CONTEXT_CANDIDATE_PREVIEW);
        let (keep_messages, first_foldable, _history_len) = guard.fold_boundary();
        let boundary = RecallBoundary {
            keep_messages,
            keep_tail_tokens: FOLD_KEEP_TAIL_TOKENS,
            compacted_count: guard.compacted_count(),
            first_foldable,
        };
        let view = RecallView::new(guard.history(), guard.folds())
            .compacted(guard.compacted_count())
            .with_pins(guard.pins())
            .with_snapshot(&snapshot)
            .with_boundary(boundary)
            .with_candidates(&candidates)
            .with_session_id(&ctx.session_id)
            .with_read_budget(guard.compaction_config().recall_read_budget_tokens);
        let output = recall::execute(&input, &view).map_err(|e| anyhow::anyhow!(e))?;
        Ok(ToolOutput::new(output))
    }
}
