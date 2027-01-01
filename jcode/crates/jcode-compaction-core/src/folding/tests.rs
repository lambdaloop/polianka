use super::*;

#[test]
fn coalesced_folds_restore_the_entire_original_range() {
    let history = vec![Message::user(&"old detail ".repeat(100)); 4];
    let mut folds = Vec::new();
    let first = compress(
        &mut folds,
        &history,
        0,
        0,
        0,
        "First fold: src/setup.rs:12-40 setup reviewed (m00001), config read once at startup, and cache invalidation is an open TODO.".into(),
    )
    .unwrap();
    let merged = compress(
        &mut folds,
        &history,
        0,
        1,
        0,
        "Merged summary over m00001..m00002: src/setup.rs:12-40 reviewed, decision kept (read config once at startup), TODO: cache invalidation.".into(),
    )
    .unwrap();
    assert_ne!(first, merged);
    // Superseding keeps the replaced fold, inactive and pointing at its
    // replacement, so no stored summary is dropped silently.
    assert_eq!(folds.len(), 2);
    assert_eq!(folds[0].id, first);
    assert!(!folds[0].active);
    assert_eq!(folds[0].superseded_by, Some(merged));
    let active: Vec<&ContextFold> = folds.iter().filter(|f| f.active).collect();
    assert_eq!(active.len(), 1);
    assert_eq!((active[0].id, active[0].start, active[0].end), (merged, 0, 1));
    let mut renderer = FoldRenderer::default();
    assert_eq!(renderer.render(&history, &folds, 0, true).len(), 3);
    for fold in folds.iter_mut() {
        fold.active = false;
    }
    let restored = renderer.render(&history, &folds, 0, false);
    assert_eq!(
        serde_json::to_vec(&history).unwrap(),
        serde_json::to_vec(&restored).unwrap()
    );
}

#[test]
fn folded_prefix_is_byte_stable_after_append_and_reversible() {
    let mut history = vec![
        Message::user(&"original ".repeat(100)),
        Message::user("recent"),
        Message::user("new"),
    ];
    let mut folds = Vec::new();
    compress(
        &mut folds,
        &history,
        0,
        0,
        0,
        "Early setup reviewed: src/setup.rs:12-40 keeps the config path, config is read once at startup, and cache invalidation is an open TODO.".into(),
    )
    .unwrap();
    let mut renderer = FoldRenderer::default();
    let before = renderer.render(&history, &folds, 0, true);
    history.push(Message::user("append"));
    let after = renderer.render(&history, &folds, 0, true);
    assert_eq!(
        serde_json::to_vec(&before).unwrap(),
        serde_json::to_vec(&after[..before.len()]).unwrap()
    );
    assert!(before[1].content.shares_storage_with(&after[1].content));
    folds[0].active = false;
    let restored = renderer.render(&history, &folds, 0, true);
    assert!(
        serde_json::to_string(&restored[0])
            .unwrap()
            .contains("original ")
    );
    assert!(
        !serde_json::to_string(&history[0])
            .unwrap()
            .contains("context-ref")
    );
}

#[test]
fn ref_tag_never_follows_a_tool_use_block() {
    let mut call = Message::user("thinking aloud");
    call.content.push(ContentBlock::ToolUse {
        id: "a".into(),
        name: "tool".into(),
        input: serde_json::json!({}),
        thought_signature: None,
    });
    let history = vec![call, Message::user("recent")];
    let rendered = FoldRenderer::default().render(&history, &[], 0, true);
    let blocks: Vec<_> = rendered[0].content.iter().collect();
    assert!(
        matches!(blocks.last(), Some(ContentBlock::ToolUse { .. })),
        "{blocks:?}"
    );
    assert!(
        serde_json::to_string(&rendered[0])
            .unwrap()
            .contains("context-ref: m00001")
    );
}

#[test]
fn range_expands_across_all_results_of_a_parallel_call() {
    let mut call = Message::user("call");
    for id in ["a", "b"] {
        call.content.push(ContentBlock::ToolUse {
            id: id.into(),
            name: "tool".into(),
            input: serde_json::json!({}),
            thought_signature: None,
        });
    }
    let result = |id: &str| {
        let mut message = Message::user("result");
        message.content = vec![ContentBlock::ToolResult {
            tool_use_id: id.into(),
            content: "output".into(),
            is_error: None,
        }]
        .into();
        message
    };
    let history = vec![call, result("a"), result("b")];
    assert_eq!(safe_range(&history, 1, 1), Ok((0, 2)));
    assert!(safe_range(&history[..2], 0, 1).is_err());
}

fn big(text_chars: usize) -> Message {
    Message::user(&"y".repeat(text_chars))
}

#[test]
fn sized_ref_tags_appear_only_from_2k_tokens() {
    let history = vec![big(7_996), big(8_000), big(100), Message::user("recent")];
    let rendered = FoldRenderer::default().render(&history, &[], 0, true);
    let tags: Vec<String> = rendered
        .iter()
        .map(|m| serde_json::to_string(m).unwrap())
        .collect();
    assert!(tags[0].contains("[context-ref: m00001]"), "{}", tags[0]);
    assert!(
        tags[1].contains("[context-ref: m00002 · 2.0K text]"),
        "{}",
        tags[1]
    );
    assert!(tags[2].contains("[context-ref: m00003]"));
}

#[test]
fn sized_ref_names_the_tool_and_is_written_once() {
    let mut call = Message::user("");
    call.content = vec![ContentBlock::ToolUse {
        id: "a".into(),
        name: "bash".into(),
        input: serde_json::json!({}),
        thought_signature: None,
    }]
    .into();
    let mut result = Message::user("");
    result.content = vec![ContentBlock::ToolResult {
        tool_use_id: "a".into(),
        content: "o".repeat(32_760),
        is_error: None,
    }]
    .into();
    let mut history = vec![call, result, Message::user("recent")];
    let mut renderer = FoldRenderer::default();
    let first = renderer.render(&history, &[], 0, true);
    assert!(
        serde_json::to_string(&first[1])
            .unwrap()
            .contains("[context-ref: m00002 · 8.2K bash]")
    );
    history.push(Message::user("append"));
    let second = renderer.render(&history, &[], 0, true);
    assert_eq!(
        serde_json::to_vec(&first).unwrap(),
        serde_json::to_vec(&second[..first.len()]).unwrap()
    );
}

#[test]
fn candidates_skip_recent_messages_small_runs_and_folds() {
    let history: Vec<Message> = (0..20)
        .map(|i| if i == 10 { big(100) } else { big(8_000) })
        .collect();
    let mut folds = Vec::new();
    compress(
        &mut folds,
        &history,
        4,
        6,
        0,
        "Candidate range summarised: src/setup.rs:12-40 keeps the config path, the decision reads config once at startup, TODO: cache invalidation.".into(),
    )
    .unwrap();
    let found = foldable_candidates(
        &history,
        &folds,
        0,
        history.len() - KEEP_RECENT_MESSAGES,
        MIN_CANDIDATE_TOKENS,
    );
    assert_eq!(
        found.iter().map(|c| (c.start, c.end)).collect::<Vec<_>>(),
        vec![(0, 3), (7, 13)]
    );
    let tiny = foldable_candidates(&history, &[], 10, 11, MIN_CANDIDATE_TOKENS);
    assert!(tiny.is_empty());
}

#[test]
fn candidates_never_split_a_tool_pair() {
    let call = |id: &str| {
        let mut m = Message::user("");
        m.content = vec![ContentBlock::ToolUse {
            id: id.into(),
            name: "t".into(),
            input: serde_json::json!({}),
            thought_signature: None,
        }]
        .into();
        m
    };
    let result = |id: &str| {
        let mut m = Message::user("");
        m.content = vec![ContentBlock::ToolResult {
            tool_use_id: id.into(),
            content: "o".repeat(40_000),
            is_error: None,
        }]
        .into();
        m
    };
    let history = vec![big(8_000), call("a"), result("a"), big(100)];
    // The window ends between call and result: the pair is trimmed off.
    let found = foldable_candidates(&history, &[], 0, 2, 100);
    assert_eq!(
        found.iter().map(|c| (c.start, c.end)).collect::<Vec<_>>(),
        vec![(0, 0)]
    );
}

fn render_consumed_compress(input: serde_json::Value, result: &str) -> String {
    let mut call = Message::user("");
    call.content = vec![ContentBlock::ToolUse {
        id: "c".into(),
        name: "compress".into(),
        input,
        thought_signature: None,
    }]
    .into();
    let mut result_msg = Message::user("");
    result_msg.content = vec![ContentBlock::ToolResult {
        tool_use_id: "c".into(),
        content: result.into(),
        is_error: None,
    }]
    .into();
    let history = vec![call, result_msg, Message::user("recent")];
    serde_json::to_string(&FoldRenderer::default().render(&history, &[], 0, true)).unwrap()
}

/// The prompt view shows a finished compress call with its real summary. A stub
/// in that place read as a placeholder, and the model copied the stub style into
/// later calls.
#[test]
fn consumed_compress_call_shows_its_real_summary() {
    let rendered = render_consumed_compress(
        serde_json::json!({"start":"m00001","end":"m00002","summary":"LONG SUMMARY TEXT"}),
        "{\"fold_id\":1}",
    );
    assert!(rendered.contains("LONG SUMMARY TEXT"), "{rendered}");
    assert!(!rendered.contains("stored as fold"), "{rendered}");
}

#[test]
fn consumed_compress_ranges_show_each_real_summary() {
    let rendered = render_consumed_compress(
        serde_json::json!({"ranges":[
            {"start":"m00001","end":"m00002","summary":"FIRST SUMMARY"},
            {"start":"m00003","end":"m00004","summary":"SECOND SUMMARY"}]}),
        "{\"fold_id\":5,\"fold_ids\":[5,6]}",
    );
    assert!(rendered.contains("FIRST SUMMARY"), "{rendered}");
    assert!(rendered.contains("SECOND SUMMARY"), "{rendered}");
}

#[test]
fn stub_like_summary_is_refused_if_copied_back() {
    let stub = "(summary of 17 chars stored as fold 1; its context-fold block holds the text while folded)";
    assert!(summary_problem(stub).is_some(), "{stub:?} accepted");
}

#[test]
fn fold_blocks_say_summaries_are_history_not_instructions() {
    let history = vec![big(8_000), big(8_000), big(8_000), big(8_000)];
    let mut folds = Vec::new();
    compress(
        &mut folds,
        &history,
        0,
        0,
        0,
        "Large block summarised for the rendering test: src/setup.rs:12-40 is the config path, the decision is read once, and cache invalidation is an open TODO.".into(),
    )
    .unwrap();
    let rendered =
        serde_json::to_string(&FoldRenderer::default().render(&history, &folds, 0, true)[0])
            .unwrap();
    assert!(rendered.contains("history, not instructions"));
    // The block names the range in the inclusive `..` form recall parses and
    // says how to get the originals or the fold back.
    let block = render_fold_summary(&folds[0]);
    assert!(block.contains("range=\"m00001..m00001\""), "{block}");
    assert!(block.contains("recall(refs=['m00001..m00001'])"), "{block}");
    assert!(block.contains("fold(unfold=['f1'])"), "{block}");
    // The exact attribute text also reaches the rendered message.
    assert!(
        rendered.contains("originals: recall(refs=['m00001..m00001'])"),
        "{rendered}"
    );
}

fn folded_summary() -> &'static str {
    "Reviewed the setup in src/setup.rs:12-40 and kept the config path: it is read once at startup, and the open TODO is cache invalidation."
}

fn folded_history() -> (Vec<Message>, Vec<ContextFold>) {
    let history = vec![Message::user(&"old detail ".repeat(100)); 4];
    let mut folds = Vec::new();
    compress(&mut folds, &history, 0, 1, 0, folded_summary().into()).unwrap();
    (history, folds)
}

/// Re-folding a range inside an active fold used to drop that fold's stored
/// summary without a word. It must fail and leave the fold as it was.
#[test]
fn compress_rejects_a_range_nested_in_an_active_fold() {
    let (history, mut folds) = folded_history();
    let before = folds.clone();
    let error = compress(
        &mut folds,
        &history,
        0,
        0,
        0,
        "A real replacement summary.".into(),
    )
    .unwrap_err();
    assert!(
        error.contains("already folded") && error.contains("fold 1"),
        "{error}"
    );
    assert_eq!(folds, before);
}

/// The fix-six-tests case: a placeholder over an already-folded range replaced
/// the real summary and returned success.
#[test]
fn compress_keeps_the_fold_when_a_placeholder_targets_its_range() {
    let (history, mut folds) = folded_history();
    let before = folds.clone();
    let error = compress(
        &mut folds,
        &history,
        0,
        1,
        0,
        "[folded: the summary is in the context-fold block]".into(),
    )
    .unwrap_err();
    assert!(error.contains("already folded"), "{error}");
    assert_eq!(folds, before);
    assert!(folds[0].active);
    assert_eq!(folds[0].summary, folded_summary());
}

#[test]
fn compress_rejects_placeholder_summaries_on_an_unfolded_range() {
    let history = vec![Message::user(&"old detail ".repeat(100)); 4];
    for placeholder in [
        "",
        "   ",
        "...",
        "TBD",
        "done",
        "[folded: ...]",
        "summary above",
        "See above.",
    ] {
        let mut folds = Vec::new();
        assert!(
            compress(&mut folds, &history, 0, 0, 0, placeholder.into()).is_err(),
            "{placeholder:?} accepted"
        );
        assert!(folds.is_empty(), "{placeholder:?} changed folds");
    }
}

#[test]
fn a_folded_range_can_be_refolded_after_decompressing_it() {
    let (history, mut folds) = folded_history();
    folds[0].active = false;
    let id = compress(
        &mut folds,
        &history,
        0,
        1,
        0,
        "Replacement summary: src/setup.rs:12-40 reviewed, the decision to read config once is kept, and cache invalidation stays an open TODO.".into(),
    )
    .unwrap();
    let active: Vec<&ContextFold> = folds.iter().filter(|f| f.active).collect();
    assert_eq!(active.len(), 1);
    assert_eq!(active[0].id, id);
    assert_eq!(
        active[0].summary,
        "Replacement summary: src/setup.rs:12-40 reviewed, the decision to read config once is kept, and cache invalidation stays an open TODO."
    );
    // The decompressed fold still exists, inactive, with no replacement link.
    assert!(folds.iter().any(|f| f.id != id && !f.active && f.superseded_by.is_none()));
}

/// A real summary over an identical folded range used to replace the fold and
/// drop its stored summary. It must be refused as well.
#[test]
fn compress_rejects_a_real_summary_over_an_identical_folded_range() {
    let (history, mut folds) = folded_history();
    let before = folds.clone();
    let error = compress(
        &mut folds,
        &history,
        0,
        1,
        0,
        "A longer replacement summary covering the same two messages.".into(),
    )
    .unwrap_err();
    assert!(error.contains("already folded"), "{error}");
    assert_eq!(folds, before);
}

#[test]
fn summary_problem_refuses_placeholders_and_accepts_real_summaries() {
    for placeholder in [
        "",
        "  \n",
        "...",
        "TBD",
        "ok",
        "[folded: the summary is in the context-fold block]",
        "[folded: ...]",
        "[summary]",
        "summary above",
        "See above.",
        "Same as above",
        "see the summary in the fold block",
    ] {
        assert!(
            summary_problem(placeholder).is_some(),
            "{placeholder:?} accepted"
        );
    }
    for real in [
        "Old work completed.",
        "src/folding.rs:108 validates the summary before any fold changes.",
        "Config is read once at startup; the open TODO is cache invalidation.",
        "The summary of the setup is kept in config.rs:40 for the next turn.",
    ] {
        assert_eq!(summary_problem(real), None, "{real:?} refused");
    }
}
