//! In-place runtime recovery shared by server-owned remote commands.
use super::*;

impl Agent {
    /// Recover the live server context without clearing history, changing the
    /// session ID, or moving work into a new laptop-owned session.
    pub(crate) fn recover_runtime_context(&mut self) -> Result<serde_json::Value> {
        // Re-scan the whole transcript, including old interrupted tool calls.
        self.reset_tool_output_tracking();
        let repaired = self.repair_missing_tool_outputs();
        let had_provider_session =
            self.provider_session_id.is_some() || self.session.provider_session_id.is_some();
        self.reset_provider_session();
        self.cache_tracker.reset();
        self.kv_cache_monitor.reset();
        self.locked_tools = None;
        let messages = self.session.provider_messages().to_vec();
        let compaction = self.registry.compaction();
        let (compaction_message, compaction_started) = match compaction.try_write() {
            Ok(mut manager) => match manager.manual_fold(&messages) {
                Ok(folded) => (
                    format!("Folded {folded} context range(s) extractively."),
                    folded > 0,
                ),
                Err(reason) => (format!("Nothing folded: {reason}"), false),
            },
            Err(_) => (
                "Cannot access compaction manager (lock held)".to_string(),
                false,
            ),
        };
        self.persist_session_now()?;
        Ok(serde_json::json!({
            "session_id": self.session.id,
            "repaired_tool_outputs": repaired,
            "provider_session_reset": had_provider_session,
            "compaction_started": compaction_started,
            "compaction_message": compaction_message,
            "history_preserved": true,
        }))
    }
}
