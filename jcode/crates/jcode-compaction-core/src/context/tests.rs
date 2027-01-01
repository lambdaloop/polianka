use super::*;
use crate::folding::compress;

fn msg(role: Role, blocks: Vec<ContentBlock>) -> Message {
    Message {
        role,
        content: blocks.into(),
        timestamp: None,
        tool_duration_ms: None,
    }
}

fn snapshot(
    messages: &[Message],
    folds: &[ContextFold],
    compacted_count: usize,
    prefix: StaticPrefix,
    token_budget: usize,
) -> ContextSnapshot {
    context_snapshot(&ContextInput {
        messages,
        folds,
        compacted_count,
        summary: None,
        prefix,
        token_budget,
        calibration: CALIBRATION_SEED,
        observed_tokens: None,
        revision: 0,
    })
}

#[test]
fn active_fold_replaces_its_range_with_the_summary_and_wrapper() {
    let history = vec![
        Message::user(&"originals ".repeat(200)),
        Message::user(&"originals ".repeat(200)),
        Message::user("recent tail"),
        Message::user("newest tail"),
    ];
    let mut folds = Vec::new();
    compress(
        &mut folds,
        &history,
        0,
        1,
        0,
        "Fold of the first two messages: src/setup.rs:12-40 decision kept, config read once at startup, and cache invalidation is an open TODO.".into(),
    )
    .unwrap();

    let snap = snapshot(&history, &folds, 0, StaticPrefix::measured(0, 0), 200_000);
    let original_chars: usize = history[0..=1].iter().map(message_char_count).sum();
    let replacement = folds[0].summary.len() + FOLD_WRAPPER_CHARS;
    assert_eq!(snap.active_folds, 1);
    assert_eq!(snap.summary_chars, replacement as u64);
    assert_eq!(
        snap.folded_chars_saved,
        (original_chars - replacement) as u64
    );
    // summary bucket + the two surviving tail messages
    let tail_chars: u64 = history[2..]
        .iter()
        .map(|message| message_char_count(message) as u64)
        .sum();
    assert_eq!(
        snap.estimated_tokens,
        replacement as u64 / 4 + tail_chars / 4
    );
}

#[test]
fn inactive_and_unrendered_folds_are_ignored() {
    let history = vec![Message::user(&"x".repeat(4_000)); 3];
    let mut folds = vec![ContextFold {
        id: 1,
        start: 0,
        end: 0,
        summary: "inactive".into(),
        active: false,
        auto: false,
        kind: crate::folding::FoldKind::Model,
        superseded_by: None,
        ..Default::default()
    }];
    let base = snapshot(&history, &folds, 0, StaticPrefix::measured(0, 0), 200_000);
    assert_eq!(base.active_folds, 0);
    assert_eq!(base.folded_chars_saved, 0);

    // Active fold behind the legacy compaction boundary: already dropped.
    folds[0].active = true;
    let behind = snapshot(&history, &folds, 1, StaticPrefix::measured(0, 0), 200_000);
    assert_eq!(behind.active_folds, 0);
    assert_eq!(behind.folded_chars_saved, 0);

    // Active fold that extends past the end of the transcript cannot render.
    folds[0].start = 2;
    folds[0].end = 5;
    let past_end = snapshot(&history, &folds, 0, StaticPrefix::measured(0, 0), 200_000);
    assert_eq!(past_end.active_folds, 0);
}

#[test]
fn images_are_charged_a_flat_token_cost_not_base64_length() {
    let history = vec![msg(
        Role::User,
        vec![ContentBlock::Image {
            media_type: "image/png".into(),
            data: "A".repeat(2_000_000),
        }],
    )];
    let snap = snapshot(&history, &[], 0, StaticPrefix::measured(0, 0), 1_000_000);
    assert_eq!(snap.buckets.image, crate::IMAGE_TOKEN_COST as u64);
    assert_eq!(snap.estimated_tokens, crate::IMAGE_TOKEN_COST as u64);
}

#[test]
fn measured_prefix_replaces_the_flat_overhead() {
    let history = vec![Message::user("hello")];
    let unmeasured = snapshot(&history, &[], 0, StaticPrefix::unmeasured(), 200_000);
    assert_eq!(
        unmeasured.buckets.system,
        (crate::SYSTEM_OVERHEAD_TOKENS * crate::CHARS_PER_TOKEN) as u64 / 4
    );

    let measured = snapshot(
        &history,
        &[],
        0,
        StaticPrefix::measured(8_000, 12_000),
        200_000,
    );
    assert_eq!(measured.buckets.system, 2_000);
    assert_eq!(measured.buckets.tools, 3_000);
    assert_eq!(measured.estimated_tokens, 5_000 + 6 / 4);
}

#[test]
fn small_budgets_do_not_get_the_flat_overhead() {
    let history = vec![Message::user("hello")];
    let snap = snapshot(&history, &[], 0, StaticPrefix::unmeasured(), 50_000);
    assert_eq!(snap.buckets.system, 0);
}

#[test]
fn legacy_summary_payload_is_charged_to_the_summaries_bucket() {
    let summary = Summary {
        text: "## Previous Conversation Summary\n\nstuff\n\n---\n\n".repeat(10),
        openai_encrypted_content: None,
        covers_up_to_turn: 3,
        original_turn_count: 3,
    };
    let history = vec![Message::user("tail")];
    let snap = context_snapshot(&ContextInput {
        messages: &history,
        folds: &[],
        compacted_count: 0,
        summary: Some(&summary),
        prefix: StaticPrefix::measured(0, 0),
        token_budget: 200_000,
        calibration: CALIBRATION_SEED,
        observed_tokens: None,
        revision: 0,
    });
    assert_eq!(snap.buckets.summaries, summary.text.len() as u64 / 4);
    assert_eq!(snap.summary_chars, summary.text.len() as u64);
}

#[test]
fn calibration_tracks_the_observed_to_estimate_ratio() {
    // One sample: estimator under-counted 2x, so the factor moves 20% of the way.
    let first = next_calibration(CALIBRATION_SEED, 4_000, 2_000);
    assert!((first - 1.2).abs() < 1e-4, "got {first}");
    // Converges to the ratio when the bias persists.
    let mut current = CALIBRATION_SEED;
    for _ in 0..50 {
        current = next_calibration(current, 4_000, 2_000);
    }
    assert!((current - 2.0).abs() < 1e-3, "got {current}");
    // Outliers are clamped, and a zero report is ignored.
    assert_eq!(
        next_calibration(1.0, 0, 2_000),
        1.0,
        "zero observations must not move calibration"
    );
    assert!(next_calibration(1.0, 1_000_000, 1_000) <= CALIBRATION_MAX);
    assert!(next_calibration(1.0, 1, 1_000_000) >= CALIBRATION_MIN);
}

#[test]
fn calibrated_snapshot_scales_the_estimate_but_not_the_observed() {
    let history = vec![Message::user(&"x".repeat(4_000))];
    let snap = context_snapshot(&ContextInput {
        messages: &history,
        folds: &[],
        compacted_count: 0,
        summary: None,
        prefix: StaticPrefix::measured(0, 0),
        token_budget: 200_000,
        calibration: 1.5,
        observed_tokens: Some(1_234),
        revision: 7,
    });
    assert_eq!(snap.estimated_tokens, 1_500);
    assert_eq!(snap.effective_tokens(), 1_234);
    assert_eq!(snap.source, ContextSource::Observed);
    assert_eq!(snap.revision, 7);
    assert_eq!(snap.limit, 200_000);
}

#[test]
fn snapshot_fold_position_matches_the_renderer() {
    use crate::folding::FoldRenderer;
    let history = vec![
        Message::user(&"a".repeat(1_000)),
        Message::user(&"b".repeat(1_000)),
        Message::user("tail one"),
        Message::user("tail two"),
    ];
    let mut folds = Vec::new();
    compress(
        &mut folds,
        &history,
        0,
        0,
        0,
        "Reviewed src/setup.rs:12-40 and kept the config path. Decision: read config once at startup. Open TODO: cache invalidation.".into(),
    )
    .unwrap();
    compress(
        &mut folds,
        &history,
        1,
        1,
        0,
        "Replacement summary: src/setup.rs:12-40 reviewed, the decision to read config once is kept, and cache invalidation stays an open TODO.".into(),
    )
    .unwrap();
    let snap = snapshot(&history, &folds, 0, StaticPrefix::measured(0, 0), 200_000);
    let rendered = FoldRenderer::default().render(&history, &folds, 0, false);
    assert_eq!(snap.active_folds, 2);
    // Two fold summaries plus the two untouched tail messages.
    assert_eq!(rendered.len(), 4);
    let rendered_chars: usize = rendered.iter().take(2).map(message_char_count).sum();
    assert!(snap.summary_chars as usize >= rendered_chars - 2 * FOLD_WRAPPER_CHARS);
}

#[test]
fn snapshot_ignores_messages_behind_the_compacted_boundary() {
    let history = vec![Message::user(&"y".repeat(4_000)); 3];
    let full = snapshot(&history, &[], 0, StaticPrefix::measured(0, 0), 200_000);
    let trimmed = snapshot(&history, &[], 2, StaticPrefix::measured(0, 0), 200_000);
    assert_eq!(trimmed.estimated_tokens, message_char_count(&history[2]) as u64 / 4);
    assert!(trimmed.estimated_tokens < full.estimated_tokens);
    assert_eq!(trimmed.compacted_count, 2);
}

#[test]
fn buckets_sum_to_the_raw_estimate() {
    let history = vec![
        Message::user("user prose here"),
        msg(
            Role::Assistant,
            vec![
                ContentBlock::Text {
                    text: "assistant prose here".into(),
                    cache_control: None,
                },
                ContentBlock::ToolUse {
                    id: "t1".into(),
                    name: "bash".into(),
                    input: serde_json::json!({"cmd": "ls"}),
                    thought_signature: None,
                },
            ],
        ),
        msg(
            Role::User,
            vec![ContentBlock::ToolResult {
                tool_use_id: "t1".into(),
                content: "x".repeat(400),
                is_error: Some(false),
            }],
        ),
    ];
    let snap = snapshot(&history, &[], 0, StaticPrefix::measured(4_000, 0), 200_000);
    assert_eq!(
        snap.buckets.total(),
        snap.buckets.system
            + snap.buckets.tools
            + snap.buckets.user
            + snap.buckets.assistant
            + snap.buckets.tool_result
            + snap.buckets.image
            + snap.buckets.reasoning
            + snap.buckets.summaries
    );
    assert_eq!(snap.buckets.system, 1_000);
    assert_eq!(snap.estimated_tokens, snap.buckets.total());
    assert!(snap.buckets.tool_result >= 100);
    assert!(snap.buckets.assistant > 0 && snap.buckets.user > 0);
}
