use anyhow::Result;
use async_trait::async_trait;
use jcode_agent_runtime::InterruptSignal;
use jcode_message_types::ToolDefinition;
use jcode_tool_types::ToolOutput;
use serde_json::Value;
use std::path::{Path, PathBuf};

/// Input key a caller sets to accept the token cost of an oversized result.
///
/// The context guard withholds any tool result too large for the remaining
/// context and states its token cost. Repeating the identical call, or setting
/// this key, spends that cost deliberately.
///
/// The key is deliberately absent from every tool schema: one more property on
/// every tool is paid on every request, while the refusal message that names
/// it is only shown when it is relevant.
pub const ACCEPT_LARGE_OUTPUT_KEY: &str = "accept_large_output";

/// Whether a tool may run concurrently with adjacent tool calls in one turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConcurrencySafety {
    /// Safe alongside other calls; the turn runner may batch contiguous calls.
    Parallel,
    /// Must run alone, in order relative to surrounding calls.
    Barrier,
}

/// How a long-running call should be handed off to background execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackgroundPolicy {
    /// Always run inline; never auto-background.
    Never,
    /// Use the configured foreground budget, or a tool-provided default.
    Auto { default_budget_ms: Option<u64> },
    /// Only background calls that explicitly ask for it; respect caller timeouts.
    Custom,
}

/// Kept to a few words: the description is repeated in every tool schema on
/// every request.
pub fn intent_schema_property() -> Value {
    serde_json::json!({ "type": "string", "description": "Plain-English purpose, 4-10 words, verb first" })
}

/// Ensure a tool parameter schema declares the shared `intent` property and
/// marks it required. Applied centrally when converting tools to provider
/// definitions so every tool (including MCP proxies) asks the model for an
/// intent without each tool wiring it manually.
pub fn ensure_intent_in_schema(mut schema: Value) -> Value {
    let Some(object) = schema.as_object_mut() else {
        return schema;
    };
    // Only touch object-shaped parameter schemas.
    let is_object_schema = object
        .get("type")
        .and_then(|t| t.as_str())
        .map(|t| t == "object")
        .unwrap_or_else(|| object.contains_key("properties"));
    if !is_object_schema {
        return schema;
    }

    let properties = object
        .entry("properties")
        .or_insert_with(|| Value::Object(serde_json::Map::new()));
    if let Some(properties) = properties.as_object_mut() {
        properties
            .entry("intent")
            .or_insert_with(intent_schema_property);
    } else {
        return schema;
    }

    match object.get_mut("required") {
        Some(Value::Array(required)) => {
            if !required.iter().any(|v| v.as_str() == Some("intent")) {
                required.push(Value::String("intent".to_string()));
            }
        }
        _ => {
            object.insert(
                "required".to_string(),
                Value::Array(vec![Value::String("intent".to_string())]),
            );
        }
    }

    schema
}

/// A request for input from the person at the terminal.
///
/// Usually this is a running command asking for a line of stdin. Tools that
/// need a structured decision (the `ask_user` tool) instead fill in
/// [`Self::questions`]; the client renders those as a question prompt and the
/// response channel then carries JSON-encoded [`AskUserAnswer`]s instead of
/// plain text.
///
/// [`AskUserAnswer`]: jcode_message_types::ask_user::AskUserAnswer
pub struct StdinInputRequest {
    pub request_id: String,
    pub prompt: String,
    pub is_password: bool,
    /// Non-empty when this is a structured question prompt.
    pub questions: Vec<jcode_message_types::ask_user::AskUserQuestion>,
    pub response_tx: tokio::sync::oneshot::Sender<String>,
}

#[derive(Clone)]
pub struct ToolContext {
    pub session_id: String,
    pub message_id: String,
    pub tool_call_id: String,
    pub working_dir: Option<PathBuf>,
    pub stdin_request_tx: Option<tokio::sync::mpsc::UnboundedSender<StdinInputRequest>>,
    pub graceful_shutdown_signal: Option<InterruptSignal>,
    pub execution_mode: ToolExecutionMode,
    pub execution_control: ExecutionControl,
}

/// Cancellation and live-output hooks for a running tool call.
#[derive(Clone, Default)]
pub struct ExecutionControl {
    pub cancel: CancellationToken,
    pub output_sink: Option<std::sync::Arc<dyn LiveOutputSink>>,
}

/// Cooperative cancellation token shared between a tool call and its owner.
#[derive(Clone)]
pub struct CancellationToken {
    tx: std::sync::Arc<tokio::sync::watch::Sender<bool>>,
}

impl Default for CancellationToken {
    fn default() -> Self {
        let (tx, _) = tokio::sync::watch::channel(false);
        Self {
            tx: std::sync::Arc::new(tx),
        }
    }
}

impl CancellationToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        let _ = self.tx.send(true);
    }

    pub fn is_cancelled(&self) -> bool {
        *self.tx.borrow()
    }

    pub async fn cancelled(&self) {
        let mut rx = self.tx.subscribe();
        if *rx.borrow() {
            return;
        }
        while rx.changed().await.is_ok() {
            if *rx.borrow() {
                return;
            }
        }
    }
}

/// Sink for incremental tool output while a background task is still running.
pub trait LiveOutputSink: Send + Sync {
    fn append(&self, chunk: &str);

    /// Switch from the bounded foreground ring buffer to appending directly to
    /// `path`. Returns the number of bytes flushed so far.
    fn promote_to_file(&self, _path: &Path) -> std::io::Result<u64> {
        Ok(0)
    }
}

/// Zero-disk-I/O foreground output buffer that becomes a live file appender
/// when the task is handed off to background execution.
#[derive(Default)]
pub struct TaskOutputSink {
    state: std::sync::Mutex<TaskOutputSinkState>,
}

#[derive(Default)]
struct TaskOutputSinkState {
    ring: std::collections::VecDeque<u8>,
    total_bytes: u64,
    file: Option<std::fs::File>,
}

/// Foreground ring capacity per running tool.
const TASK_OUTPUT_RING_CAP: usize = 64 * 1024;

impl TaskOutputSink {
    pub fn new() -> Self {
        Self::default()
    }
}

impl LiveOutputSink for TaskOutputSink {
    fn append(&self, chunk: &str) {
        if chunk.is_empty() {
            return;
        }
        let mut state = match self.state.lock() {
            Ok(state) => state,
            Err(poisoned) => poisoned.into_inner(),
        };
        state.total_bytes += chunk.len() as u64;
        if let Some(file) = state.file.as_mut() {
            use std::io::Write;
            let _ = file.write_all(chunk.as_bytes());
            return;
        }
        state.ring.extend(chunk.as_bytes());
        let excess = state.ring.len().saturating_sub(TASK_OUTPUT_RING_CAP);
        if excess > 0 {
            state.ring.drain(..excess);
        }
    }

    fn promote_to_file(&self, path: &Path) -> std::io::Result<u64> {
        let mut state = match self.state.lock() {
            Ok(state) => state,
            Err(poisoned) => poisoned.into_inner(),
        };
        if state.file.is_some() {
            return Ok(state.total_bytes);
        }
        let mut file = std::fs::File::create(path)?;
        use std::io::Write;
        let (front, back) = state.ring.as_slices();
        file.write_all(front)?;
        file.write_all(back)?;
        file.flush()?;
        state.file = Some(file);
        state.ring.clear();
        Ok(state.total_bytes)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolExecutionMode {
    AgentTurn,
    Direct,
}

impl ToolContext {
    pub fn for_subcall(&self, tool_call_id: String) -> Self {
        Self {
            session_id: self.session_id.clone(),
            message_id: self.message_id.clone(),
            // Child labels such as `batch-1-compile_remote` repeat across
            // batches. Preserve the parent invocation identity so idempotent
            // services distinguish new jobs while retries keep the same key.
            // Length-prefix the parent to make the composition unambiguous.
            tool_call_id: format!(
                "{}:{}:{}",
                self.tool_call_id.len(),
                self.tool_call_id,
                tool_call_id
            ),
            working_dir: self.working_dir.clone(),
            stdin_request_tx: self.stdin_request_tx.clone(),
            graceful_shutdown_signal: self.graceful_shutdown_signal.clone(),
            execution_mode: self.execution_mode,
            execution_control: self.execution_control.clone(),
        }
    }

    pub fn resolve_path(&self, path: &Path) -> PathBuf {
        if path.is_absolute() {
            path.to_path_buf()
        } else if let Some(ref base) = self.working_dir {
            base.join(path)
        } else {
            path.to_path_buf()
        }
    }
}

/// A tool that can be executed by the agent.
#[async_trait]
pub trait Tool: Send + Sync {
    /// Tool name (must match what's sent to the API).
    fn name(&self) -> &str;

    /// Whether adjacent calls may execute concurrently.
    fn concurrency_safety(&self) -> ConcurrencySafety {
        ConcurrencySafety::Barrier
    }

    /// How long this tool may run in the foreground before auto-backgrounding.
    fn background_policy(&self) -> BackgroundPolicy {
        BackgroundPolicy::Auto {
            default_budget_ms: None,
        }
    }

    /// Original MCP identity, independent of the provider-facing registry alias.
    fn mcp_identity(&self) -> Option<(&str, &str)> {
        None
    }

    /// Whether to advertise this tool to the model. Compatibility-only tools
    /// can remain executable without adding a redundant API definition.
    fn model_visible(&self) -> bool {
        true
    }

    /// Human-readable description.
    fn description(&self) -> &str;

    /// JSON Schema for the input parameters.
    fn parameters_schema(&self) -> Value;

    /// Execute the tool with the given input.
    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput>;

    /// Convert to API tool definition.
    fn to_definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: self.name().to_string(),
            description: self.description().to_string(),
            input_schema: ensure_intent_in_schema(self.parameters_schema()),
            defer_loading: false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn subcall_ids_are_parent_scoped_and_retry_stable() {
        let mut context = ToolContext {
            session_id: "same-session".into(),
            message_id: "same-message".into(),
            tool_call_id: "first-batch".into(),
            working_dir: None,
            stdin_request_tx: None,
            graceful_shutdown_signal: None,
            execution_mode: ToolExecutionMode::AgentTurn,
            execution_control: Default::default(),
        };
        let label = "batch-1-compile_remote".to_string();
        let first = context.for_subcall(label.clone());
        assert_eq!(
            first.tool_call_id,
            context.for_subcall(label.clone()).tool_call_id
        );
        assert_ne!(
            first.tool_call_id,
            context
                .for_subcall("batch-2-compile_remote".into())
                .tool_call_id
        );
        context.tool_call_id = "second-batch".into();
        let second = context.for_subcall(label);
        assert_ne!(first.tool_call_id, second.tool_call_id);
        assert_eq!(first.session_id, second.session_id);
        assert_eq!(first.message_id, second.message_id);
    }

    #[test]
    fn ensure_intent_adds_property_and_required() {
        let schema = serde_json::json!({
            "type": "object",
            "required": ["command"],
            "properties": {
                "command": {"type": "string"}
            }
        });
        let out = ensure_intent_in_schema(schema);
        assert!(out["properties"]["intent"].is_object());
        let required: Vec<_> = out["required"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|v| v.as_str())
            .collect();
        assert!(required.contains(&"command"));
        assert!(required.contains(&"intent"));
    }

    #[test]
    fn ensure_intent_creates_required_array_when_missing() {
        let schema = serde_json::json!({
            "type": "object",
            "properties": {}
        });
        let out = ensure_intent_in_schema(schema);
        assert_eq!(out["required"], serde_json::json!(["intent"]));
    }

    #[test]
    fn ensure_intent_preserves_existing_intent_property() {
        let schema = serde_json::json!({
            "type": "object",
            "required": ["intent"],
            "properties": {
                "intent": {"type": "string", "description": "custom"}
            }
        });
        let out = ensure_intent_in_schema(schema);
        assert_eq!(out["properties"]["intent"]["description"], "custom");
        assert_eq!(
            out["required"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|v| v.as_str() == Some("intent"))
                .count(),
            1
        );
    }

    #[test]
    fn ensure_intent_skips_non_object_schemas() {
        let schema = serde_json::json!({"type": "string"});
        let out = ensure_intent_in_schema(schema.clone());
        assert_eq!(out, schema);
    }
}

#[cfg(test)]
mod escape_hatch_tests {
    use super::*;

    #[test]
    fn never_adds_the_escape_hatch_to_a_schema() {
        // The flag would ride on every tool on every request. The refusal
        // message names it instead, and repeating the call also accepts.
        let mcp_shaped = serde_json::json!({
            "type": "object",
            "required": ["path"],
            "properties": { "path": { "type": "string" } }
        });
        let out = ensure_intent_in_schema(mcp_shaped);
        assert!(out["properties"].get(ACCEPT_LARGE_OUTPUT_KEY).is_none());
        assert_eq!(out["properties"]["intent"], intent_schema_property());
        let required: Vec<&str> = out["required"]
            .as_array()
            .expect("required array")
            .iter()
            .filter_map(|v| v.as_str())
            .collect();
        assert!(required.contains(&"intent"));
        assert!(!required.contains(&ACCEPT_LARGE_OUTPUT_KEY));
    }

    #[test]
    fn never_overwrites_a_schema_that_declares_the_flag_itself() {
        let custom = serde_json::json!({
            "type": "object",
            "properties": {
                ACCEPT_LARGE_OUTPUT_KEY: { "type": "boolean", "description": "custom" }
            }
        });
        let out = ensure_intent_in_schema(custom);
        assert_eq!(
            out["properties"][ACCEPT_LARGE_OUTPUT_KEY]["description"], "custom",
            "a tool's own declaration must survive injection"
        );
    }

    #[test]
    fn the_schema_key_matches_what_the_guard_reads() {
        // The registry reads this exact constant off raw tool input. If the two
        // ever diverge, the flag would be advertised but never honored, which is
        // worse than not offering it at all.
        assert_eq!(ACCEPT_LARGE_OUTPUT_KEY, "accept_large_output");
    }
}
