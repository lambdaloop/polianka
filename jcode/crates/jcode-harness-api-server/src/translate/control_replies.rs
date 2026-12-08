//! Pending control reply contracts and terminal error correlation.

use super::{ApiEvent, BridgeState, ErrorCode, ServerFrame, Value};

#[derive(Debug, Clone, PartialEq)]
pub(super) enum SimpleKind {
    RuntimeCommand,
    Detach,
    Tools,
    ToolControl,
    /// A `tool_result` under `call_ids_v2`: acknowledged with `tool_result_ack`.
    ToolResultAck {
        call_id: String,
    },
    Ping,
    History,
    /// Receipt-only controls: cancel, soft interrupts, auth/usage invalidation,
    /// and the legacy background-tool fallback. Their handlers do not reject
    /// the control after ack (an idle interrupt can separately fail its turn).
    Ok,
    /// Fallible controls acknowledge receipt first, then finish with done/error.
    OkOnDone,
    /// Rewind controls finish with a replacement history rather than done.
    OkOnHistory,
    /// Awaiting `model_changed`, which carries its own error field.
    Model,
    ContextCap,
    /// Awaiting `reasoning_effort_changed`.
    ReasoningEffort,
    /// Awaiting `compacted_history`.
    Compact,
    /// Awaiting the catalog reply that answers `list_models`.
    Models,
    RuntimeInfo,
    /// Awaiting `background_tool_result`.
    BackgroundTool,
    /// Awaiting `soft_interrupts_cancelled`.
    SoftInterruptCancel,
    Credential {
        provider: String,
        configured: bool,
    },
}

impl BridgeState {
    /// A rejected control is not a failed model turn. Preserve streaming state
    /// and correlate only its request, retiring its completion bookkeeping.
    pub(super) fn control_error_reply(&mut self, id: u64, event: &Value) -> Option<ServerFrame> {
        let index = self
            .pending_simple
            .iter()
            .position(|(pending_id, _, kind)| {
                *pending_id == id
                    && matches!(
                        kind,
                        SimpleKind::Tools
                            | SimpleKind::ToolControl
                            | SimpleKind::ToolResultAck { .. }
                            | SimpleKind::OkOnDone
                            | SimpleKind::OkOnHistory
                    )
            })?;
        let (_, api_id, kind) = self.pending_simple.remove(index);
        self.pending_control_done_ids.remove(&id);
        self.pending_activity_snapshots.remove(&id);
        let message = event["message"].as_str().unwrap_or("").to_string();
        let code = if matches!(kind, SimpleKind::ToolResultAck { .. })
            && message.starts_with("stale_call")
        {
            ErrorCode::StaleCall
        } else {
            ErrorCode::Internal
        };
        Some(ServerFrame::reply(
            api_id,
            ApiEvent::Error { code, message },
        ))
    }
}
