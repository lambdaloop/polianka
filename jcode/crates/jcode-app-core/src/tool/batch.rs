use super::{Registry, Tool, ToolContext, ToolOutput, WeakRegistry};
use crate::bus::{BatchSubcallProgress, BatchSubcallState};
use crate::message::ToolCall;
use anyhow::Result;
use async_trait::async_trait;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::time::Duration;

const MAX_PARALLEL: usize = 10;

const BATCH_DESCRIPTION: &str = "Run independent tool calls in parallel (1-10). Each tool_calls entry contains tool, intent, and the tool's normal arguments as sibling fields. Do not batch dependent calls or nest batch.";

pub(crate) fn generic_batch_schema() -> Value {
    json!({
        "type": "object",
        "required": ["tool_calls"],
        "properties": {
            "intent": super::intent_schema_property(),
            "tool_calls": {
                "type": "array",
                "items": {
                    "type": "object",
                    "required": ["tool", "intent"],
                    "properties": {
                        "tool": {
                            "type": "string",
                            "description": "Tool name."
                        },
                        "intent": super::intent_schema_property()
                    },
                    "additionalProperties": true
                },
                "minItems": 1,
                "maxItems": 10
            }
        }
    })
}

fn ordered_batch_subcalls(
    subcalls: &[(usize, String, Value)],
    running: &HashMap<usize, ToolCall>,
    failures: &HashMap<usize, bool>,
) -> Vec<BatchSubcallProgress> {
    let mut ordered: Vec<BatchSubcallProgress> = subcalls
        .iter()
        .map(|(i, tool_name, parameters)| {
            let tool_call = running.get(i).cloned().unwrap_or_else(|| ToolCall {
                id: format!("batch-{}-{}", i + 1, tool_name),
                name: tool_name.clone(),
                input: parameters.clone(),
                intent: ToolCall::intent_from_input(parameters),
                thought_signature: None,
            });
            let state = if running.contains_key(i) {
                BatchSubcallState::Running
            } else if failures.get(i).copied().unwrap_or(false) {
                BatchSubcallState::Failed
            } else {
                BatchSubcallState::Succeeded
            };

            BatchSubcallProgress {
                index: i + 1,
                tool_call,
                state,
            }
        })
        .collect();
    ordered.sort_by_key(|entry| entry.index);
    ordered
}

pub struct BatchTool {
    registry: WeakRegistry,
}

impl BatchTool {
    pub(super) fn new(registry: WeakRegistry) -> Self {
        Self { registry }
    }
}

#[derive(Deserialize)]
struct BatchInput {
    tool_calls: Vec<ToolCallInput>,
}

#[derive(Deserialize, Clone)]
struct ToolCallInput {
    #[serde(alias = "name")]
    tool: String,
    #[serde(default)]
    parameters: Option<Value>,
}

impl ToolCallInput {
    fn resolved_parameters(self) -> (String, Value) {
        if let Some(params) = self.parameters {
            return (self.tool, params);
        }
        (self.tool, Value::Object(Default::default()))
    }
}

/// Try to fix common LLM mistakes in batch tool_calls:
/// - Parameters placed at the same level as "tool" instead of nested under "parameters"
/// - "name" used instead of "tool" for the tool name key
/// - "arguments", "args", or "input" used instead of "parameters"
fn normalize_batch_input(mut input: Value) -> Value {
    if let Some(calls) = input.get_mut("tool_calls").and_then(|v| v.as_array_mut()) {
        for call in calls.iter_mut() {
            if let Some(obj) = call.as_object_mut() {
                // Normalize "name" -> "tool" if the model used the wrong key
                if !obj.contains_key("tool")
                    && let Some(name_val) = obj.remove("name")
                {
                    obj.insert("tool".to_string(), name_val);
                }

                if !obj.contains_key("parameters") {
                    for alias in ["arguments", "args", "input"] {
                        if let Some(alias_val) = obj.remove(alias) {
                            obj.insert("parameters".to_string(), alias_val);
                            break;
                        }
                    }
                }

                // Canonical batch calls may keep the display intent beside
                // `parameters`. Forward it into the effective tool input so
                // live progress events and the nested tool execution retain it.
                let top_level_intent = obj
                    .get("intent")
                    .and_then(|value| value.as_str())
                    .map(str::trim)
                    .filter(|intent| !intent.is_empty())
                    .map(ToString::to_string);
                if let Some(intent) = top_level_intent
                    && let Some(params) = obj.get_mut("parameters").and_then(Value::as_object_mut)
                {
                    params.insert("intent".to_string(), Value::String(intent));
                }

                // Same forwarding for the oversized-output opt-in. The context
                // guard runs per sub-call inside registry.execute(), so a flag
                // left beside `parameters` would be silently dropped and the
                // sub-call withheld again. Models place it at either level.
                let top_level_accept = obj
                    .get(jcode_tool_core::ACCEPT_LARGE_OUTPUT_KEY)
                    .filter(|value| !value.is_null())
                    .cloned();
                if let Some(accept) = top_level_accept
                    && let Some(params) = obj.get_mut("parameters").and_then(Value::as_object_mut)
                    && !params.contains_key(jcode_tool_core::ACCEPT_LARGE_OUTPUT_KEY)
                {
                    params.insert(jcode_tool_core::ACCEPT_LARGE_OUTPUT_KEY.to_string(), accept);
                }

                if !obj.contains_key("parameters") && obj.contains_key("tool") {
                    let tool_name = obj.get("tool").cloned();
                    let mut params = serde_json::Map::new();
                    let keys: Vec<String> = obj.keys().filter(|k| *k != "tool").cloned().collect();
                    for key in keys {
                        if let Some(val) = obj.remove(&key) {
                            params.insert(key, val);
                        }
                    }
                    if !params.is_empty() {
                        obj.insert("parameters".to_string(), Value::Object(params));
                    }
                    if let Some(name) = tool_name {
                        obj.insert("tool".to_string(), name);
                    }
                }
            }
        }
    }
    input
}

#[async_trait]
impl Tool for BatchTool {
    fn name(&self) -> &str {
        "batch"
    }

    fn description(&self) -> &str {
        BATCH_DESCRIPTION
    }

    fn parameters_schema(&self) -> Value {
        generic_batch_schema()
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let registry = self
            .registry
            .upgrade()
            .ok_or_else(|| anyhow::anyhow!("Batch tool registry is no longer available"))?;
        let input = normalize_batch_input(input);
        let params: BatchInput = serde_json::from_value(input)?;

        if params.tool_calls.is_empty() {
            return Err(anyhow::anyhow!("No tool calls provided"));
        }

        if params.tool_calls.len() > MAX_PARALLEL {
            return Err(anyhow::anyhow!(
                "Maximum {} parallel tool calls allowed",
                MAX_PARALLEL
            ));
        }

        // Check for disallowed tools
        for tc in &params.tool_calls {
            if Registry::resolve_tool_name(&tc.tool) == "batch" {
                return Err(anyhow::anyhow!("Cannot batch the 'batch' tool"));
            }
        }

        // Execute all tools in parallel, emitting progress events as each completes
        let num_tools = params.tool_calls.len();
        use futures::StreamExt;
        let subcalls: Vec<(usize, String, Value)> = params
            .tool_calls
            .into_iter()
            .enumerate()
            .map(|(i, tc)| {
                let (tool_name, parameters) = tc.resolved_parameters();
                // Display and dispatch the canonical name (e.g. `functions.bash`
                // -> `bash`) while keeping SDK custom tool names intact.
                let tool_name =
                    Registry::resolve_tool_name_for_session(&ctx.session_id, &tool_name)
                        .to_string();
                (i, tool_name, parameters)
            })
            .collect();

        let mut running: HashMap<usize, ToolCall> = subcalls
            .iter()
            .map(|(i, tool_name, parameters)| {
                (
                    *i,
                    ToolCall {
                        id: format!("batch-{}-{}", i + 1, tool_name),
                        name: tool_name.clone(),
                        input: parameters.clone(),
                        intent: ToolCall::intent_from_input(parameters),
                        thought_signature: None,
                    },
                )
            })
            .collect();

        crate::bus::Bus::global().publish(crate::bus::BusEvent::BatchProgress(
            crate::bus::BatchProgress {
                session_id: ctx.session_id.clone(),
                tool_call_id: ctx.tool_call_id.clone(),
                total: num_tools,
                completed: 0,
                last_completed: None,
                running: running.values().cloned().collect(),
                subcalls: ordered_batch_subcalls(&subcalls, &running, &HashMap::new()),
            },
        ));

        let mut stream: futures::stream::FuturesUnordered<_> = subcalls
            .iter()
            .map(|(i, tool_name, parameters)| {
                let registry = registry.clone();
                let i = *i;
                let tool_name = tool_name.clone();
                let parameters = parameters.clone();
                let sub_ctx = ctx.for_subcall(format!("batch-{}-{}", i + 1, tool_name.clone()));
                async move {
                    let result =
                        execute_batch_subcall(registry, tool_name.clone(), parameters, sub_ctx)
                            .await;
                    (i, tool_name, result)
                }
            })
            .collect();

        let mut results: Vec<(usize, String, Result<ToolOutput>)> = Vec::with_capacity(num_tools);
        let mut failures: HashMap<usize, bool> = HashMap::new();
        let mut completed_count = 0usize;
        while let Some((i, tool_name, result)) = stream.next().await {
            completed_count += 1;
            let failed = result.is_err();
            running.remove(&i);
            failures.insert(i, failed);
            crate::bus::Bus::global().publish(crate::bus::BusEvent::BatchProgress(
                crate::bus::BatchProgress {
                    session_id: ctx.session_id.clone(),
                    tool_call_id: ctx.tool_call_id.clone(),
                    total: num_tools,
                    completed: completed_count,
                    last_completed: Some(tool_name.clone()),
                    running: running.values().cloned().collect(),
                    subcalls: ordered_batch_subcalls(&subcalls, &running, &failures),
                },
            ));
            results.push((i, tool_name, result));
        }
        // Restore original order
        results.sort_by_key(|(i, _, _)| *i);

        // Format results
        let mut output = String::new();
        let mut images = Vec::new();
        let mut success_count = 0;
        let mut error_count = 0;
        let mut failed_tools = Vec::new();

        for (i, tool_name, result) in results {
            output.push_str(&format!("--- [{}] {} ---\n", i + 1, tool_name));
            match result {
                Ok(out) => {
                    success_count += 1;
                    // Preserve attachments in subcall order, just like the text.
                    // The agent emits them against the visible parent batch call
                    // and persists them with its aggregate tool result.
                    images.extend(out.images);
                    let max_per_tool = 50_000 / num_tools.max(1);
                    if out.output.len() > max_per_tool {
                        output.push_str(crate::util::truncate_str(&out.output, max_per_tool));
                        output.push_str("...\n(truncated)");
                    } else {
                        output.push_str(&out.output);
                    }
                }
                Err(e) => {
                    error_count += 1;
                    failed_tools.push(tool_name.clone());
                    output.push_str(&format!("Error: {}", e));
                }
            }
            output.push_str("\n\n");
        }

        if error_count > 0 {
            crate::logging::warn(&format!(
                "[tool:batch] {} of {} subcalls failed for {} in session {}: {}",
                error_count,
                num_tools,
                ctx.tool_call_id,
                ctx.session_id,
                failed_tools.join(", ")
            ));
        }

        output.push_str(&format!(
            "Completed: {} succeeded, {} failed",
            success_count, error_count
        ));

        let mut result = ToolOutput::new(output);
        result.images = images;
        Ok(result)
    }
}

/// Each subcall gets its own foreground budget. Fast siblings finish inline;
/// slow ones are adopted as background tasks so the batch can return without
/// holding up the turn (their completion wakes the agent later).
async fn execute_batch_subcall(
    registry: Registry,
    tool_name: String,
    parameters: Value,
    ctx: ToolContext,
) -> Result<ToolOutput> {
    let budget = Duration::from_millis(crate::config::config().tools.auto_background_timeout_ms);
    let excluded = matches!(
        tool_name.as_str(),
        "ask_user" | "todo" | "compress" | "decompress" | "context_status" | "selfdev"
    ) || tool_name.starts_with("hub_")
        || (tool_name == "bg" && parameters.get("action").and_then(Value::as_str) == Some("wait"))
        || (tool_name == "swarm"
            && parameters.get("action").and_then(Value::as_str) == Some("await_members"));
    let explicit_ms = parameters
        .get("timeout_ms")
        .or_else(|| parameters.get("timeout"))
        .and_then(Value::as_u64)
        .or_else(|| {
            parameters
                .get("timeout_seconds")
                .and_then(Value::as_f64)
                .map(|s| (s * 1000.0) as u64)
        });
    let can_handoff = !excluded
        && budget > Duration::ZERO
        && !explicit_ms.is_some_and(|ms| ms <= budget.as_millis() as u64 + 2_000);
    if !can_handoff {
        return registry.execute(&tool_name, parameters, ctx).await;
    }
    let session = ctx.session_id.clone();
    let display_name = parameters
        .get("intent")
        .and_then(Value::as_str)
        .map(|intent| {
            crate::util::truncate_str(&intent.split_whitespace().collect::<Vec<_>>().join(" "), 28)
                .to_string()
        })
        .filter(|name| !name.is_empty());
    let running_registry = registry.clone();
    let running_name = tool_name.clone();
    let cancel_token = ctx.execution_control.cancel.clone();
    let cancel: Option<std::sync::Arc<dyn Fn() + Send + Sync>> =
        Some(std::sync::Arc::new(move || cancel_token.cancel()));
    let mut handle = match crate::runtime_activity::spawn_session(&session, async move {
        running_registry
            .execute(&running_name, parameters, ctx)
            .await
    }) {
        Some(handle) => handle,
        None => {
            return Err(anyhow::anyhow!(
                "Session transfer in progress; subcall not accepted"
            ));
        }
    };
    tokio::select! {
        biased;
        result = &mut handle => result.map_err(|e| anyhow::anyhow!("Batch subcall panicked: {e}"))?,
        _ = tokio::time::sleep(budget) => {
            let info = crate::background::global()
                .adopt_with_options_and_cancel(
                    &tool_name,
                    display_name,
                    &session,
                    true,
                    true,
                    handle,
                    cancel,
                )
                .await;
            Ok(ToolOutput::new(format!(
                "Moved to background (task_id: {}, wake: on) after {}s. Its result will be delivered automatically when it finishes.",
                info.task_id,
                budget.as_secs_f64()
            )))
        }
    }
}

#[cfg(test)]
#[path = "batch_tests.rs"]
mod batch_tests;
