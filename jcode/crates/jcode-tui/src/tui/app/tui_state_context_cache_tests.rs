use super::*;
use crate::compaction::{ContextBuckets, ContextSnapshot, ContextSource};
use crate::tui::app::tests::create_test_app;

fn engine_snapshot(observed: Option<u64>, estimated: u64) -> ContextSnapshot {
    ContextSnapshot {
        observed_tokens: observed,
        estimated_tokens: estimated,
        source: if observed.is_some() {
            ContextSource::Observed
        } else {
            ContextSource::Estimated
        },
        calibration: 1.0,
        buckets: ContextBuckets {
            system: 1_000,
            tools: 500,
            user: 200,
            assistant: 100,
            tool_result: 300,
            image: 0,
            reasoning: 50,
            summaries: 25,
        },
        folded_chars_saved: 4_000,
        active_folds: 2,
        compacted_count: 0,
        summary_chars: 100,
        revision: 7,
        limit: 256_000,
    }
}

#[test]
fn remote_context_snapshot_uses_published_engine_state() {
    let mut app = create_test_app();
    app.is_remote = true;
    // Before the server publishes anything the widget must say so, not walk
    // the transcript and invent a number.
    let before = app.context_snapshot();
    assert!(before.engine.is_none());
    assert!(!before.fresh);
    assert_eq!(before.estimated_tokens(), None);

    app.context_state = Some(engine_snapshot(None, 48_000));
    let after = app.context_snapshot();
    assert!(after.fresh);
    assert_eq!(after.estimated_tokens(), Some(48_000));
    let engine = after.engine.as_ref().expect("engine snapshot");
    assert_eq!(engine.active_folds, 2);
    assert_eq!(engine.folded_chars_saved, 4_000);
    let info = after.info.expect("info");
    assert_eq!(info.total_chars, 4 * (1_000 + 500 + 200 + 100 + 300 + 50 + 25));
}

#[test]
fn local_context_snapshot_reads_live_manager() {
    let mut app = create_test_app();
    app.is_remote = false;
    let snapshot = app.context_snapshot();
    assert!(snapshot.fresh);
    let engine = snapshot.engine.expect("local manager snapshot");
    assert_eq!(engine.limit, 200_000);
}

#[test]
fn context_display_snapshot_estimated_tokens_prefers_engine() {
    let mut app = create_test_app();
    app.context_info.system_prompt_chars = 4_000;
    app.context_info.total_chars = 4_000;
    let snapshot = crate::tui::ContextDisplaySnapshot {
        info: Some(app.context_info.clone()),
        engine: Some(engine_snapshot(None, 48_000)),
        revision: 0,
        fresh: true,
    };
    assert_eq!(snapshot.estimated_tokens(), Some(48_000));
    let legacy = crate::tui::ContextDisplaySnapshot {
        info: Some(app.context_info.clone()),
        engine: None,
        revision: 0,
        fresh: true,
    };
    assert_eq!(legacy.estimated_tokens(), Some(1_000));
}
