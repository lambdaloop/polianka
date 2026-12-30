use super::*;

pub(super) fn foreground_budget() -> Duration {
    Duration::from_millis(crate::config::config().tools.auto_background_timeout_ms)
}

pub(super) fn automatic_handoff_reason(budget: Duration) -> String {
    format!("automatically after {} seconds", budget.as_secs_f64())
}

pub(super) fn auto_background_allowed(
    name: &str,
    input: &serde_json::Value,
    budget: Duration,
) -> bool {
    // Human decisions, control-plane/wait tools, and self-dev reloads must
    // finish in the live turn that owns the response channel.
    let never = matches!(
        name,
        "ask_user" | "todo" | "compress" | "decompress" | "context_status" | "selfdev" | "batch"
    ) || name.starts_with("hub_")
        || (name == "bg" && input.get("action").and_then(|value| value.as_str()) == Some("wait"))
        || (name == "swarm"
            && input.get("action").and_then(|value| value.as_str()) == Some("await_members"));
    if never {
        return false;
    }
    // Respect an explicit caller timeout shorter than (or within 2s of) the
    // foreground budget: the tool should time out itself instead of being
    // handed off right before completion.
    let explicit_ms = input
        .get("timeout_ms")
        .or_else(|| input.get("timeout"))
        .and_then(|value| value.as_u64())
        .or_else(|| {
            input
                .get("timeout_seconds")
                .and_then(|value| value.as_f64())
                .map(|seconds| (seconds * 1000.0) as u64)
        });
    if explicit_ms.is_some_and(|ms| ms <= budget.as_millis() as u64 + 2_000) {
        return false;
    }
    true
}

pub(crate) fn handoff_stub_message(name: &str, task_id: &str, reason: &str) -> String {
    format!(
        "Moved to background (task_id: {task_id}, wake: on) {reason}. Its output and any images will be delivered automatically when it finishes. Continue independent work now, or end your turn cleanly if nothing independent remains; only call bg(action=\"wait\") (for {name}) if you need to block immediately or inspect progress."
    )
}

/// Name a handed-off task after the call's `intent`, so wait rows read
/// "Waiting for Run parser tests" instead of "Waiting for bash".
pub(super) fn handoff_display_name(input: &serde_json::Value) -> Option<String> {
    let intent = input.get("intent")?.as_str()?;
    let intent = intent.split_whitespace().collect::<Vec<_>>().join(" ");
    (!intent.is_empty()).then(|| crate::util::truncate_str(&intent, 28).to_string())
}

/// SDK callbacks and nonstreaming turns use the same policy as TUI turns.
pub(in crate::agent) async fn execute_with_background(
    registry: Registry,
    name: String,
    input: serde_json::Value,
    mut ctx: ToolContext,
) -> Result<crate::tool::ToolOutput> {
    let output_sink: std::sync::Arc<dyn jcode_tool_core::LiveOutputSink> = ctx
        .execution_control
        .output_sink
        .clone()
        .unwrap_or_else(|| std::sync::Arc::new(jcode_tool_core::TaskOutputSink::new()));
    ctx.execution_control.output_sink = Some(output_sink);
    execute_with_background_budget(registry, name, input, ctx, foreground_budget()).await
}

async fn execute_with_background_budget(
    registry: Registry,
    name: String,
    input: serde_json::Value,
    ctx: ToolContext,
    budget: Duration,
) -> Result<crate::tool::ToolOutput> {
    let auto_background = auto_background_allowed(&name, &input, budget);
    let session_id = ctx.session_id.clone();
    let tool_name = name.clone();
    let display_name = handoff_display_name(&input);
    let cancel_token = ctx.execution_control.cancel.clone();
    let cancel: Option<std::sync::Arc<dyn Fn() + Send + Sync>> =
        Some(std::sync::Arc::new(move || cancel_token.cancel()));
    let output_sink = ctx.execution_control.output_sink.clone();
    let mut work = crate::runtime_activity::spawn_session(&session_id, async move {
        registry.execute(&tool_name, input, ctx).await
    })
    .ok_or_else(|| anyhow::anyhow!("Session transfer in progress; tool not accepted"))?;
    tokio::select! {
        biased;
        result = &mut work => result.map_err(|e| anyhow::anyhow!("Tool task panicked: {}", e))?,
        _ = tokio::time::sleep(budget), if auto_background && !budget.is_zero() => {
            let info = crate::background::global()
                .adopt_with_output_control(
                    &name,
                    display_name,
                    &session_id,
                    true,
                    crate::tool::auto_handoff_wake(),
                    work,
                    cancel,
                    output_sink,
                )
                .await;
            Ok(crate::tool::ToolOutput::new(handoff_stub_message(
                &name,
                &info.task_id,
                &format!("automatically after {} seconds", budget.as_secs_f64()),
            )))
        }
    }
}

/// Returns true for an automatic handoff, false for a user/reload signal.
pub(super) async fn wait_for_tool_handoff(
    bg: &InterruptSignal,
    shutdown: &InterruptSignal,
    auto_background: bool,
    budget: Duration,
) -> bool {
    tokio::select! {
        biased;
        _ = shutdown.notified() => false,
        _ = bg.notified() => false,
        _ = tokio::time::sleep(budget), if auto_background && !budget.is_zero() => true,
    }
}

#[cfg(test)]
#[path = "turn_streaming_mpsc_handoff_tests.rs"]
mod handoff_tests;

pub(super) fn reload_interrupted_tool_result(tc: &ToolCall, elapsed_secs: f64) -> (String, bool) {
    if tc.name == "selfdev" {
        return ("Reload initiated. Process restarting...".to_string(), false);
    }

    let action = tc
        .input
        .get("action")
        .and_then(|value| value.as_str())
        .unwrap_or("");
    let is_wait_like =
        (tc.name == "bg" && action == "wait") || (tc.name == "swarm" && action == "await_members");

    if is_wait_like {
        let input = serde_json::to_string(&tc.input).unwrap_or_else(|_| "{}".to_string());
        return (
            format!(
                "[Tool '{}' wait interrupted by server reload after {:.1}s. The underlying operation may still be running. Resume the wait by rerunning the same tool call with input: {}]",
                tc.name, elapsed_secs, input
            ),
            false,
        );
    }

    (
        format!(
            "[Tool '{}' interrupted by server reload after {:.1}s]",
            tc.name, elapsed_secs
        ),
        true,
    )
}

/// Called only after automatic continuations have been exhausted.
pub(super) fn incomplete_turn_stop(stop_reason: Option<&str>) -> Option<ServerEvent> {
    let reason = stop_reason?;
    if Agent::should_continue_after_stop_reason(reason)
        || Agent::is_stranded_tool_use_stop(Some(reason))
    {
        Some(ServerEvent::TurnStopped {
            reason: crate::protocol::TurnStopReason::LimitReached,
            message: format!(
                "The provider stopped with {reason} after automatic continuation attempts were exhausted. Output may be incomplete."
            ),
            provider_stop_reason: Some(reason.to_string()),
        })
    } else {
        None
    }
}
