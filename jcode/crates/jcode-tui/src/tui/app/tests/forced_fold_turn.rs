use crate::config::CompactionPolicy;
use crate::message::{ContentBlock, Message, Role, ToolDefinition};
use jcode_provider_core::RequestOptions;

/// Tool-only transcript: `pairs` tool call/result pairs plus a trailing user
/// prompt, so the last message is not a tool result (a turn boundary) and the
/// oldest run is a foldable, non-prose candidate.
fn foldable_transcript(pairs: usize, chars: usize) -> Vec<Message> {
    let mut messages = Vec::new();
    for i in 0..pairs {
        let id = format!("call_{i}");
        messages.push(Message {
            role: Role::Assistant,
            content: vec![ContentBlock::ToolUse {
                id: id.clone(),
                name: "bash".to_string(),
                input: serde_json::json!({ "command": "ls" }),
                thought_signature: None,
            }]
            .into(),
            timestamp: None,
            tool_duration_ms: None,
        });
        messages.push(Message::tool_result(&id, &"x".repeat(chars), false));
    }
    messages.push(Message::user("continue"));
    messages
}

/// Soft ceiling below the projected prompt and a hard ceiling far above it, so
/// the gate reaches a non-overflow `FoldNow` and the forced-turn branch is the
/// one that decides. `force_fold_turn` is the knob under test.
///
/// The retention tail is switched off: the default 64k-token tail would cover
/// this synthetic transcript end to end and leave nothing foldable.
fn forced_turn_policy(force_fold_turn: bool, hard_limit_tokens: usize) -> CompactionPolicy {
    CompactionPolicy {
        force_fold_turn: Some(force_fold_turn),
        sweep_soft_limit_tokens: Some(20_000),
        sweep_hard_limit_tokens: Some(hard_limit_tokens),
        sweep_min_cut_fraction: Some(0.0),
        fold_keep_tail_tokens: Some(0),
        ..Default::default()
    }
}

fn fold_tool() -> Vec<ToolDefinition> {
    vec![ToolDefinition::new(
        "fold",
        "Fold a context range",
        serde_json::json!({ "type": "object" }),
    )]
}

/// Drive one request assembly's gate. The turn loop resets `request_options`
/// before every gate run, so the helper does the same.
fn run_gate(app: &mut App, tools: &[ToolDefinition]) {
    app.request_options = RequestOptions::none();
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(app.apply_sweep_gate(tools));
}

fn seed_foldable_app(
    force_fold_turn: bool,
    hard_limit_tokens: usize,
) -> (App, TelemetryHomeGuard, tempfile::TempDir) {
    let home = tempfile::tempdir().expect("temp dir");
    let guard = TelemetryHomeGuard::new(home.path());
    let mut app = create_test_app();
    app.context_limit = 200_000;
    app.messages = foldable_transcript(10, 9_000);
    let compaction = app.registry.compaction();
    compaction
        .try_write()
        .expect("compaction manager writable")
        .apply_policy(&forced_turn_policy(force_fold_turn, hard_limit_tokens));
    (app, guard, home)
}

#[test]
fn sweep_gate_forces_one_fold_turn_when_the_nudge_was_declined() {
    let _env_lock = crate::storage::lock_test_env();
    let (mut app, _guard, _home) = seed_foldable_app(true, 1_000_000);
    let tools = fold_tool();
    let compaction = app.registry.compaction();
    // The model already declined the last fold offer.
    app.fold_nudge_outstanding = true;

    // First assembly: the gate is inside its cooldown and only counts the call.
    run_gate(&mut app, &tools);
    assert_eq!(app.request_options, RequestOptions::none());
    assert!(compaction.try_read().unwrap().folds().is_empty());

    // Second assembly: the gate would fold extractively, but the declined nudge
    // turns that into one forced `fold` turn instead.
    run_gate(&mut app, &tools);
    assert_eq!(app.request_options, RequestOptions::forced_tool("fold"));
    {
        let manager = compaction.try_read().unwrap();
        assert!(
            manager.folds().is_empty(),
            "the forced turn replaces the extractive fold"
        );
        assert_eq!(
            manager.last_sweep_report().map(|report| report.reason.as_str()),
            Some("forced_fold_turn")
        );
        assert_eq!(
            app.forced_fold_turn_revision,
            Some(manager.context_revision())
        );
    }

    // The model still did not fold: the same trigger never forces twice, the
    // extractive fallback runs.
    run_gate(&mut app, &tools);
    assert_eq!(app.request_options, RequestOptions::none());
    assert!(
        !compaction.try_read().unwrap().folds().is_empty(),
        "the extractive fallback commits once the forced turn was spent"
    );
}

#[test]
fn sweep_gate_commits_extractively_when_the_nudge_was_not_declined() {
    let _env_lock = crate::storage::lock_test_env();
    let (mut app, _guard, _home) = seed_foldable_app(true, 1_000_000);
    let tools = fold_tool();
    let compaction = app.registry.compaction();

    // No fold offer is outstanding, so the gate never asks the model.
    run_gate(&mut app, &tools);
    run_gate(&mut app, &tools);
    assert_eq!(app.request_options, RequestOptions::none());
    assert!(!compaction.try_read().unwrap().folds().is_empty());
}

#[test]
fn sweep_gate_never_forces_a_fold_turn_on_hard_overflow() {
    let _env_lock = crate::storage::lock_test_env();
    let (mut app, _guard, _home) = seed_foldable_app(true, 5_000);
    let tools = fold_tool();
    let compaction = app.registry.compaction();
    app.fold_nudge_outstanding = true;

    // Hard overflow bypasses the cooldown and never waits for the model, even
    // with a declined nudge and the config knob on.
    run_gate(&mut app, &tools);
    assert_eq!(app.request_options, RequestOptions::none());
    assert!(!compaction.try_read().unwrap().folds().is_empty());
    let report = compaction
        .try_read()
        .unwrap()
        .last_sweep_report()
        .cloned()
        .expect("gate report");
    assert!(report.overflow, "the tiny hard ceiling overflows");
}
