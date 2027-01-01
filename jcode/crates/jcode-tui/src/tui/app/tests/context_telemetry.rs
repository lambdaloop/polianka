// Per-turn context telemetry sidecar (plan 1.1). One JSON row per provider
// request, carrying the numbers the meter is driven by plus the fold that
// landed since the previous request. Rows must stay numbers and labels only.

use crate::session_telemetry::{ContextTelemetryRow, telemetry_row_path};

struct TelemetryHomeGuard {
    previous: Option<std::ffi::OsString>,
}

impl TelemetryHomeGuard {
    fn new(path: &std::path::Path) -> Self {
        let previous = std::env::var_os("JCODE_HOME");
        crate::env::set_var("JCODE_HOME", path);
        Self { previous }
    }
}

impl Drop for TelemetryHomeGuard {
    fn drop(&mut self) {
        match self.previous.take() {
            Some(previous) => crate::env::set_var("JCODE_HOME", previous),
            None => crate::env::remove_var("JCODE_HOME"),
        }
    }
}

fn read_telemetry_rows(session_id: &str) -> Vec<ContextTelemetryRow> {
    let path = telemetry_row_path(session_id).expect("session id is path-safe");
    let text = std::fs::read_to_string(path).unwrap_or_default();
    text.lines()
        .map(|line| serde_json::from_str(line).expect("telemetry row parses"))
        .collect()
}

/// One completed provider request: begin, report usage, record completion.
fn complete_test_request(
    app: &mut App,
    input: u64,
    cache_read: u64,
    cache_creation: u64,
) -> Option<u64> {
    let messages = vec![Message::user("prompt")];
    app.begin_kv_cache_request(&messages, &[], "system", "");
    app.streaming.streaming_input_tokens = input;
    app.streaming.streaming_cache_read_tokens = Some(cache_read);
    app.streaming.streaming_cache_creation_tokens = Some(cache_creation);
    app.apply_stream_usage_input_report(Some(input), Some(cache_read), Some(cache_creation), None);
    let observed = app.current_stream_context_tokens();
    assert!(app.record_completed_stream_cache_usage());
    observed
}

#[test]
fn context_telemetry_row_records_numbers_and_fold_flags_once() {
    let _env_lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().expect("temp dir");
    let _home = TelemetryHomeGuard::new(home.path());
    let mut app = create_test_app();
    app.context_limit = 256_000;

    let observed = complete_test_request(&mut app, 1_000, 119_000, 2_000);

    app.handle_compaction_event(crate::compaction::CompactionEvent {
        trigger: "model_driven".to_string(),
        pre_tokens: Some(150_000),
        post_tokens: Some(90_000),
        tokens_saved: Some(60_000),
        duration_ms: Some(0),
        messages_dropped: None,
        messages_compacted: Some(12),
        summary_chars: Some(4_000),
        active_messages: Some(30),
    });
    // The pre-fold report belongs to the old shape, so a new one is needed
    // before the next row can carry an observed count again.
    complete_test_request(&mut app, 1_000, 80_000, 1_000);
    complete_test_request(&mut app, 900, 81_000, 500);

    let rows = read_telemetry_rows(&app.session.id);
    assert_eq!(rows.len(), 3, "one row per provider request");

    let first = &rows[0];
    assert_eq!(first.session, app.session.id);
    assert!(first.turn >= 1, "turn counter is one-based");
    assert_eq!(first.provider.as_deref(), Some("mock"));
    assert_eq!(
        first.accounting.as_deref(),
        Some("inclusive"),
        "an unknown provider is inclusive; the old code double counted it"
    );
    assert_eq!(first.observed_tokens, observed);
    assert_eq!(first.limit, Some(256_000));
    assert!(first.estimated_tokens.is_some(), "estimate travels with the row");
    assert_eq!(first.cache_read, Some(119_000));
    assert_eq!(first.cache_write, Some(2_000));
    assert_eq!(first.fold_kind, None, "no fold before the first request");
    assert_eq!(first.saved_this_turn, None);

    let second = &rows[1];
    assert_eq!(
        second.fold_kind.as_deref(),
        Some("model_driven"),
        "the fold that landed since the previous request is named once"
    );
    assert_eq!(second.saved_this_turn, Some(60_000));

    let third = &rows[2];
    assert_eq!(third.fold_kind, None, "fold flags are consumed, not repeated");
    assert_eq!(third.saved_this_turn, None);
    assert!(third.revision.unwrap_or(0) >= first.revision.unwrap_or(0));
}

#[test]
fn context_telemetry_row_applies_declared_split_accounting() {
    let _env_lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().expect("temp dir");
    let _home = TelemetryHomeGuard::new(home.path());
    let mut app = create_named_provider_test_app("Claude", "claude-opus-5-5");
    app.context_limit = 1_000_000;

    let observed = complete_test_request(&mut app, 1_000, 119_000, 2_000);

    let rows = read_telemetry_rows(&app.session.id);
    assert_eq!(rows.len(), 1);
    let row = &rows[0];
    assert_eq!(row.provider.as_deref(), Some("Claude"));
    assert_eq!(row.model.as_deref(), Some("claude-opus-5-5"));
    assert_eq!(row.accounting.as_deref(), Some("split"));
    assert_eq!(
        row.observed_tokens,
        Some(122_000),
        "split providers report the uncached tail separately"
    );
    assert_eq!(row.observed_tokens, observed);
}

#[test]
fn context_telemetry_row_carries_the_sweep_gate_decision() {
    let _env_lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().expect("temp dir");
    let _home = TelemetryHomeGuard::new(home.path());
    let mut app = create_test_app();
    app.context_limit = 200_000;

    // The gate runs at request assembly; a one-message transcript defers with
    // nothing to fold, and that decision lands in the telemetry row.
    let messages = vec![Message::user("prompt")];
    let decision = {
        let compaction = app.registry.compaction();
        let mut manager = compaction.try_write().expect("compaction manager writable");
        manager.sweep_gate(&messages, 200_000, 8_192, true)
    };
    assert!(decision.is_defer(), "nothing foldable in a tiny transcript");

    complete_test_request(&mut app, 1_000, 0, 0);

    let rows = read_telemetry_rows(&app.session.id);
    assert_eq!(rows.len(), 1);
    let row = &rows[0];
    assert_eq!(row.gate.as_deref(), Some("defer"));
    assert_eq!(row.reason.as_deref(), Some("nothing_foldable"));
    assert!(row.projected.is_some(), "the gate projection travels with the row");
    assert!(row.usable_window.unwrap_or(0) > 0);
    assert_eq!(row.ranges, Some(0));
    assert_eq!(row.overflow, Some(false));

    // The report is consumed once: the next row carries no stale gate answer.
    complete_test_request(&mut app, 1_000, 0, 0);
    let rows = read_telemetry_rows(&app.session.id);
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[1].gate, None);
    assert_eq!(rows[1].reason, None);
}
