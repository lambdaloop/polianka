//! Per-connection tool configuration rewriting for `tool_timeouts`.

use super::*;

/// Largest callback timeout a host may request, in milliseconds.
pub(super) const MAX_TOOL_TIMEOUT_MS: u64 = 3_600_000;

impl BridgeState {
    /// Turn `custom[i].timeout_ms` into the daemon's `tool_timeouts_ms` map and
    /// mark the overlay `call_ids_v2` when that cap was granted. Without the
    /// `tool_timeouts` cap a `timeout_ms` is refused rather than ignored, so a
    /// host never believes a long tool is protected when it is not.
    pub(super) fn rewrite_tool_config(&self, tools: &Value) -> Result<Value, String> {
        let mut tools = tools.clone();
        let mut timeouts = serde_json::Map::new();
        if let Some(custom) = tools.get_mut("custom").and_then(Value::as_array_mut) {
            for tool in custom {
                let Some(object) = tool.as_object_mut() else {
                    continue;
                };
                let Some(timeout) = object.remove("timeout_ms") else {
                    continue;
                };
                if timeout.is_null() {
                    continue;
                }
                if !self.tool_timeouts {
                    return Err("timeout_ms needs the tool_timeouts capability".into());
                }
                let ms = timeout
                    .as_u64()
                    .filter(|ms| (1..=MAX_TOOL_TIMEOUT_MS).contains(ms))
                    .ok_or_else(|| {
                        format!("timeout_ms must be between 1 and {MAX_TOOL_TIMEOUT_MS}")
                    })?;
                let name = object.get("name").and_then(Value::as_str).unwrap_or("");
                timeouts.insert(name.to_string(), Value::from(ms));
            }
        }
        if !timeouts.is_empty() {
            tools["tool_timeouts_ms"] = Value::Object(timeouts);
        }
        if self.call_ids_v2 {
            tools["call_ids_v2"] = Value::Bool(true);
        }
        Ok(tools)
    }
}
