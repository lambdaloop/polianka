use super::*;
use crate::provider::{EventStream, Provider};
use std::sync::Arc;
use std::time::{Duration, Instant};

struct MockSummaryProvider;

#[async_trait::async_trait]
impl Provider for MockSummaryProvider {
    async fn complete(
        &self,
        _messages: &[Message],
        _tools: &[crate::message::ToolDefinition],
        _system: &str,
        _resume_session_id: Option<&str>,
    ) -> Result<EventStream> {
        Ok(Box::pin(futures::stream::empty()))
    }

    fn name(&self) -> &str {
        "mock-summary"
    }

    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(MockSummaryProvider)
    }

    async fn complete_simple(&self, prompt: &str, _system: &str) -> Result<String> {
        Ok(format!("summary({} chars)", prompt.len()))
    }

    async fn complete_simple_with_usage(
        &self,
        prompt: &str,
        system: &str,
    ) -> Result<(String, jcode_provider_core::SimpleCompletionUsage)> {
        Ok((
            self.complete_simple(prompt, system).await?,
            jcode_provider_core::SimpleCompletionUsage::default(),
        ))
    }
}

fn make_text_message(role: Role, text: &str) -> Message {
    Message {
        role,
        content: vec![ContentBlock::Text {
            text: text.to_string(),
            cache_control: None,
        }]
        .into(),
        timestamp: None,
        tool_duration_ms: None,
    }
}

// ── ensure_context_fits tests ──────────────────────────────

// ── hard_compact_with edge cases ────────────────────────────────

// ── safe_compaction_cutoff: tool call/result pair integrity ─────────

#[test]
fn test_safe_cutoff_preserves_tool_pairs() {
    // Messages: [user, assistant(tool_use), user(tool_result), assistant, user]
    // If cutoff tries to split between tool_use and tool_result, it should back up
    let messages = vec![
        make_text_message(Role::User, "do something"),
        Message {
            role: Role::Assistant,
            content: vec![ContentBlock::ToolUse {
                id: "tool_1".to_string(),
                name: "bash".to_string(),
                input: serde_json::json!({"command": "ls"}),
                thought_signature: None,
            }]
            .into(),
            timestamp: None,
            tool_duration_ms: None,
        },
        Message {
            role: Role::User,
            content: vec![ContentBlock::ToolResult {
                tool_use_id: "tool_1".to_string(),
                content: "file1.txt\nfile2.txt".to_string(),
                is_error: Some(false),
            }]
            .into(),
            timestamp: None,
            tool_duration_ms: None,
        },
        make_text_message(Role::Assistant, "I see the files"),
        make_text_message(Role::User, "thanks"),
    ];

    // Try to cut between tool_use (index 1) and tool_result (index 2)
    let cutoff = safe_compaction_cutoff(&messages, 2);
    // Should move back to include the tool_use at index 1
    assert!(
        cutoff <= 1,
        "cutoff should back up to include tool_use (got {})",
        cutoff
    );
}

#[test]
fn test_safe_cutoff_no_tool_pairs() {
    let messages = vec![
        make_text_message(Role::User, "hello"),
        make_text_message(Role::Assistant, "hi"),
        make_text_message(Role::User, "how are you"),
        make_text_message(Role::Assistant, "fine"),
    ];

    let cutoff = safe_compaction_cutoff(&messages, 2);
    assert_eq!(cutoff, 2, "no tool pairs, cutoff should stay unchanged");
}

#[test]
fn test_safe_cutoff_handles_chained_tool_dependencies_without_rescan() {
    let messages = vec![
        Message {
            role: Role::Assistant,
            content: vec![ContentBlock::ToolUse {
                id: "tool_a".to_string(),
                name: "read".to_string(),
                input: serde_json::json!({"file": "a.txt"}),
                thought_signature: None,
            }]
            .into(),
            timestamp: None,
            tool_duration_ms: None,
        },
        make_text_message(Role::User, "intermediate"),
        Message {
            role: Role::Assistant,
            content: vec![
                ContentBlock::ToolResult {
                    tool_use_id: "tool_a".to_string(),
                    content: "a contents".to_string(),
                    is_error: Some(false),
                },
                ContentBlock::ToolUse {
                    id: "tool_b".to_string(),
                    name: "grep".to_string(),
                    input: serde_json::json!({"pattern": "foo"}),
                    thought_signature: None,
                },
            ]
            .into(),
            timestamp: None,
            tool_duration_ms: None,
        },
        Message {
            role: Role::User,
            content: vec![ContentBlock::ToolResult {
                tool_use_id: "tool_b".to_string(),
                content: "foo".to_string(),
                is_error: Some(false),
            }]
            .into(),
            timestamp: None,
            tool_duration_ms: None,
        },
        make_text_message(Role::Assistant, "done"),
    ];

    let cutoff = safe_compaction_cutoff(&messages, 3);
    assert_eq!(
        cutoff, 0,
        "cutoff should walk back through nested tool dependencies until the kept suffix is self-contained"
    );
}

// ── emergency_truncate_with ─────────────────────────────────────

#[test]
fn test_emergency_truncate_skips_small_results() {
    let mut manager = CompactionManager::new().with_budget(1_000);
    let mut messages = vec![Message {
        role: Role::User,
        content: vec![ContentBlock::ToolResult {
            tool_use_id: "tool_1".to_string(),
            content: "small output".to_string(),
            is_error: Some(false),
        }]
        .into(),
        timestamp: None,
        tool_duration_ms: None,
    }];
    manager.notify_message_added();

    let truncated = manager.emergency_truncate_with(&mut messages);
    assert_eq!(truncated, 0, "should not truncate small results");
}

// ── Double compaction ───────────────────────────────────────────

#[test]
fn test_invalid_compacted_count_does_not_resurrect_full_transcript_after_new_turn() {
    let mut manager = CompactionManager::new().with_budget(1_000);
    let mut messages = Vec::new();
    for i in 0..30 {
        messages.push(make_text_message(
            Role::User,
            &format!("old turn {} {}", i, "x".repeat(120)),
        ));
        manager.notify_message_added();
    }

    manager.compacted_count = 500;
    manager.active_summary = Some(Summary {
        text: "# Existing summary".to_string(),
        openai_encrypted_content: None,
        covers_up_to_turn: 500,
        original_turn_count: 500,
    });

    let before_new_turn = manager.messages_for_api_with(&messages);
    assert_eq!(before_new_turn.len(), 1);
    assert_eq!(manager.compacted_count(), messages.len());

    messages.push(make_text_message(Role::User, "new turn after restore"));
    manager.notify_message_added();

    let after_new_turn = manager.messages_for_api_with(&messages);
    assert_eq!(
        after_new_turn.len(),
        2,
        "request should contain summary plus only the new active turn"
    );
    match &after_new_turn[1].content[0] {
        ContentBlock::Text { text, .. } => assert_eq!(text, "new turn after restore"),
        _ => panic!("expected new active text turn"),
    }
}

// ── messages_for_api_with after compaction ──────────────────────

#[test]
fn test_messages_for_api_with_summary_prepended() {
    let mut manager = CompactionManager::new().with_budget(500);
    let mut messages = Vec::new();
    for i in 0..20 {
        messages.push(make_text_message(Role::User, &format!("turn {}", i)));
        manager.notify_message_added();
    }
    // Legacy sessions carry a stored summary block; the provider view must keep
    // prepending it ahead of the active messages.
    manager.compacted_count = 10;
    manager.active_summary = Some(Summary {
        text: "# Existing summary".to_string(),
        openai_encrypted_content: None,
        covers_up_to_turn: 10,
        original_turn_count: 10,
    });

    let api_msgs = manager.messages_for_api_with(&messages);
    // First message should be the summary
    assert_eq!(api_msgs[0].role, Role::User);
    match &api_msgs[0].content[0] {
        ContentBlock::Text { text, .. } => {
            assert!(text.starts_with("## Previous Conversation Summary"));
        }
        _ => panic!("expected text"),
    }
    // Only the messages past the summary boundary are sent.
    assert!(api_msgs.len() < messages.len());
}

#[test]
fn persisted_state_restore_and_exports_share_encrypted_body() {
    let body: Arc<str> = "encrypted-body-".repeat(128 * 1024).into();
    let state = crate::session::StoredCompactionState {
        folds: Vec::new(),
        summary_text: "summary".into(),
        openai_encrypted_content: Some(body.clone()),
        covers_up_to_turn: 3,
        original_turn_count: 7,
        compacted_count: 2,
        pins: Vec::new(),
    };
    let before = serde_json::to_vec(&state).unwrap();
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(&state, 10);
    assert!(Arc::ptr_eq(
        &body,
        manager
            .active_summary
            .as_ref()
            .unwrap()
            .openai_encrypted_content
            .as_ref()
            .unwrap()
    ));
    let mut exported = manager.persisted_state().unwrap();
    let second_export = manager.persisted_state().unwrap();
    assert!(Arc::ptr_eq(
        &body,
        exported.openai_encrypted_content.as_ref().unwrap()
    ));
    assert!(Arc::ptr_eq(
        &body,
        second_export.openai_encrypted_content.as_ref().unwrap()
    ));
    assert_eq!(serde_json::to_vec(&exported).unwrap(), before);
    exported.summary_text.push_str(" changed");
    assert!(Arc::ptr_eq(
        &body,
        exported.openai_encrypted_content.as_ref().unwrap()
    ));
    exported.openai_encrypted_content = None;
    assert!(manager.persisted_state_matches(Some(&state)));
    assert_eq!(
        serde_json::to_vec(&manager.persisted_state().unwrap()).unwrap(),
        before
    );
}

#[test]
fn test_persisted_state_matches_is_exact_for_every_field_and_absence() {
    let mut manager = CompactionManager::new();
    assert!(manager.persisted_state_matches(None));
    let state = crate::session::StoredCompactionState {
        folds: Vec::new(),
        summary_text: "summary".into(),
        openai_encrypted_content: Some("encrypted".repeat(128 * 1024).into()),
        covers_up_to_turn: 3,
        original_turn_count: 7,
        compacted_count: 2,
        pins: Vec::new(),
    };
    assert!(!manager.persisted_state_matches(Some(&state)));
    manager.restore_persisted_state(&state, 10);
    assert!(!manager.persisted_state_matches(None));
    assert!(manager.persisted_state_matches(Some(&state)));
    let mut variants = vec![state.clone(); 6];
    variants[0].summary_text.push('!');
    variants[1].openai_encrypted_content = Some(
        format!(
            "{}!",
            variants[1].openai_encrypted_content.as_ref().unwrap()
        )
        .into(),
    );
    variants[2].openai_encrypted_content = None;
    variants[3].covers_up_to_turn += 1;
    variants[4].original_turn_count += 1;
    variants[5].compacted_count += 1;
    for candidate in variants.iter().chain(std::iter::once(&state)) {
        assert_eq!(
            manager.persisted_state_matches(Some(candidate)),
            manager.persisted_state().as_ref() == Some(candidate),
        );
    }
    // Restoration may clamp the compacted count. Compare the exported view,
    // not the original input or just the summary text.
    manager.restore_persisted_state(&state, 1);
    assert!(!manager.persisted_state_matches(Some(&state)));
    assert!(manager.persisted_state_matches(manager.persisted_state().as_ref()));
    let mut text_only = state;
    text_only.openai_encrypted_content = None;
    manager.restore_persisted_state(&text_only, 10);
    assert!(manager.persisted_state_matches(Some(&text_only)));
}

#[test]
#[ignore = "optional large-payload comparison timing probe, not RSS"]
fn persisted_state_comparison_probe() {
    let state = crate::session::StoredCompactionState {
        folds: Vec::new(),
        summary_text: "summary".into(),
        openai_encrypted_content: Some("encrypted".repeat(1024 * 1024).into()),
        covers_up_to_turn: 3,
        original_turn_count: 7,
        compacted_count: 2,
        pins: Vec::new(),
    };
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(&state, 10);
    let iterations = 128;
    let start = std::time::Instant::now();
    for _ in 0..iterations {
        assert_eq!(
            std::hint::black_box(manager.persisted_state()).as_ref(),
            Some(&state)
        );
    }
    let owned_us = start.elapsed().as_micros();
    let start = std::time::Instant::now();
    for _ in 0..iterations {
        assert!(manager.persisted_state_matches(Some(std::hint::black_box(&state))));
    }
    let borrowed_us = start.elapsed().as_micros();
    eprintln!(
        "payload_bytes={} comparisons={} owned_export_us={} borrowed_exact_us={}",
        state.openai_encrypted_content.as_ref().unwrap().len(),
        iterations,
        owned_us,
        borrowed_us
    );
}

// ── context_usage accuracy ──────────────────────────────────────

#[test]
fn test_context_usage_with_both_estimate_and_observed() {
    let _lock = crate::storage::lock_test_env();
    let mut manager = CompactionManager::new().with_budget(200_000);
    // Build messages totalling ~50k chars = ~12.5k token estimate
    let mut messages = Vec::new();
    for i in 0..50 {
        messages.push(make_text_message(
            Role::User,
            &format!("{} {}", i, "a".repeat(1000)),
        ));
        manager.notify_message_added();
    }

    // Without observed tokens, usage should be based on char estimate
    let usage_no_observed = manager.context_usage_with(&messages);
    assert!(
        usage_no_observed < 0.2,
        "char estimate should be low: {}",
        usage_no_observed
    );

    // With observed tokens at 160k, should use observed (higher) value
    manager.update_observed_input_tokens(160_000);
    let usage_with_observed = manager.context_usage_with(&messages);
    assert!(
        usage_with_observed >= 0.79,
        "should use observed tokens: {}",
        usage_with_observed
    );
}

#[test]
fn test_context_usage_after_compaction_resets_observed() {
    let mut manager = CompactionManager::new().with_budget(1_000);
    let mut messages = Vec::new();
    for i in 0..20 {
        messages.push(make_text_message(
            Role::User,
            &format!("msg {} pad {}", i, "x".repeat(50)),
        ));
        manager.notify_message_added();
    }
    manager.prepare_context_folds(&messages);
    manager.update_observed_input_tokens(960);

    // Folding should reset observed_input_tokens
    manager
        .compress_context(
            "m00001",
            "m00010",
            "folded turns 1 through 10: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".to_string(),
        )
        .expect("should fold");
    assert!(
        manager.observed_input_tokens.is_none(),
        "observed_input_tokens should be cleared after a fold"
    );

    // After folding, usage should be based on the remaining estimate
    let post_usage = manager.context_usage_with(&messages);
    assert!(
        post_usage < CRITICAL_THRESHOLD,
        "post-fold usage should be below critical: {}",
        post_usage
    );
}

#[test]
fn test_recover_within_budget_summary_line_variants() {
    let dropped_only = EmergencyRecovery {
        pre_usage: 1.6,
        dropped: Some(7),
        truncated: 0,
    };
    let line = dropped_only.summary_line(dropped_only.pre_usage);
    assert!(line.contains("dropped 7 old messages"));
    assert!(line.contains("160%"));
    assert!(!line.contains("truncated"));

    let dropped_and_truncated = EmergencyRecovery {
        pre_usage: 2.0,
        dropped: Some(3),
        truncated: 2,
    };
    let line = dropped_and_truncated.summary_line(dropped_and_truncated.pre_usage);
    assert!(line.contains("dropped 3 old messages"));
    assert!(line.contains("truncated 2 tool result(s)"));

    let truncate_only = EmergencyRecovery {
        pre_usage: 1.2,
        dropped: None,
        truncated: 5,
    };
    let line = truncate_only.summary_line(truncate_only.pre_usage);
    assert!(line.contains("shortened 5 large tool result(s)"));
    assert!(!line.contains("dropped"));
}

#[test]
fn max_context_tokens_caps_budget_from_large_window_models() {
    // A 1M-window model with the default 0.80 trigger lets a session reach
    // ~800k tokens per request before anything folds. The operator cap bounds
    // that regardless of what the provider advertises.
    let cfg = crate::config::CompactionConfig {
        max_context_tokens: 200_000,
        ..Default::default()
    };
    assert_eq!(CompactionManager::capped_budget(&cfg, 1_000_000), 200_000);
    // A model smaller than the cap keeps its own window.
    assert_eq!(CompactionManager::capped_budget(&cfg, 128_000), 128_000);
}

#[test]
fn max_context_tokens_zero_means_no_cap() {
    let cfg = crate::config::CompactionConfig::default();
    assert_eq!(CompactionManager::capped_budget(&cfg, 1_000_000), 1_000_000);
}

#[test]
fn max_context_tokens_applies_at_construction_and_reloads_before_requests() {
    let _lock = crate::storage::lock_test_env();
    struct RestoreHome(Option<std::ffi::OsString>);
    impl Drop for RestoreHome {
        fn drop(&mut self) {
            if let Some(home) = &self.0 {
                crate::env::set_var("JCODE_HOME", home);
            } else {
                crate::env::remove_var("JCODE_HOME");
            }
            crate::config::Config::invalidate_cache();
        }
    }
    let home = tempfile::tempdir().unwrap();
    let _restore = RestoreHome(std::env::var_os("JCODE_HOME"));
    crate::env::set_var("JCODE_HOME", home.path());
    let mut cfg = crate::config::Config::default();
    cfg.compaction.max_context_tokens = 50_000;
    cfg.save().unwrap();
    let mut manager = CompactionManager::new();
    assert_eq!(manager.token_budget(), 50_000);
    manager.set_budget(1_000_000);
    assert_eq!(manager.token_budget(), 50_000);

    cfg.compaction.max_context_tokens = 10_000;
    cfg.save().unwrap();
    manager.refresh_context_cap();
    assert_eq!(manager.token_budget(), 10_000);

    cfg.compaction.max_context_tokens = 80_000;
    cfg.save().unwrap();
    manager.set_budget(128_000);
    assert_eq!(manager.token_budget(), 80_000);

    cfg.compaction.max_context_tokens = 0;
    cfg.save().unwrap();
    manager.refresh_context_cap();
    assert_eq!(manager.token_budget(), 128_000);

    // An override replaces the global ceiling, but never exceeds the model.
    cfg.compaction.max_context_tokens = 10_000;
    cfg.save().unwrap();
    manager.set_context_cap_override(Some(200_000));
    assert_eq!(manager.context_cap_override(), Some(200_000));
    assert_eq!(manager.token_budget(), 128_000);
    manager.set_budget(1_000_000);
    assert_eq!(manager.token_budget(), 200_000);
    cfg.compaction.max_context_tokens = 5_000;
    cfg.save().unwrap();
    manager.refresh_context_cap();
    assert_eq!(manager.token_budget(), 200_000);
    manager.set_context_cap_override(Some(2_000));
    assert_eq!(manager.token_budget(), 2_000);
    manager.set_budget(1_000);
    assert_eq!(manager.token_budget(), 1_000);
    assert_eq!(manager.context_cap_override(), Some(2_000));
    manager.set_budget(128_000);
    manager.set_context_cap_override(Some(0));
    assert_eq!(manager.context_cap_override(), None);
    assert_eq!(manager.token_budget(), 5_000);
    manager.set_context_cap_override(Some(30_000));
    manager.set_context_cap_override(None);
    assert_eq!(manager.token_budget(), 5_000);
}

#[path = "compaction_native_usage_tests.rs"]
mod native_usage;

#[test]
fn compaction_summary_rejects_refusals_and_empty_text_issue_2089() {
    for bad in [
        "",
        "   ",
        "I'm sorry, but I cannot assist with that request.",
        "I\u{2019}m sorry, but I can\u{2019}t help with that.",
        "I can't assist with that.",
    ] {
        assert!(
            validate_compaction_summary(bad.to_string()).is_err(),
            "{bad:?}"
        );
    }
    let real = "## Task\nThe user is fixing compaction. Earlier the assistant said \"I can't help with that\" about a deploy, then continued. ".repeat(4);
    assert!(validate_compaction_summary(real).is_ok());
}

struct RefusingSummaryProvider;

#[async_trait::async_trait]
impl Provider for RefusingSummaryProvider {
    async fn complete(
        &self,
        _messages: &[Message],
        _tools: &[crate::message::ToolDefinition],
        _system: &str,
        _resume_session_id: Option<&str>,
    ) -> Result<EventStream> {
        Ok(Box::pin(futures::stream::iter(vec![
            Ok(crate::message::StreamEvent::TextDelta(
                "I'm sorry, but I cannot assist with that request.".into(),
            )),
            Ok(crate::message::StreamEvent::MessageEnd {
                stop_reason: Some("content_filter".into()),
            }),
        ])))
    }

    fn name(&self) -> &str {
        "refusing"
    }

    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(RefusingSummaryProvider)
    }
}

#[tokio::test]
async fn refused_compaction_keeps_original_messages_issue_2089() {
    let messages: Vec<Message> = (0..28)
        .map(|i| {
            make_text_message(
                if i % 2 == 0 {
                    Role::User
                } else {
                    Role::Assistant
                },
                &format!("turn {i}"),
            )
        })
        .collect();
    let err =
        generate_compaction_artifact(Arc::new(RefusingSummaryProvider), messages.clone(), None)
            .await
            .err()
            .expect("refused summary must fail");
    assert!(format!("{err:#}").contains("guardrail"), "{err:#}");

    let mut manager = CompactionManager::new().with_budget(1_000);
    manager.seed_restored_messages(messages.len());
    manager.update_observed_input_tokens(10_000);
    let _ = manager.force_compact_with(&messages, Arc::new(RefusingSummaryProvider));
    let deadline = Instant::now() + Duration::from_secs(5);
    while manager.is_compacting() && Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(10)).await;
        manager.check_and_apply_compaction_with(&messages);
    }
    assert_eq!(manager.compacted_count(), 0);
    assert_eq!(manager.summary_chars(), 0);
}

#[tokio::test]
async fn transfer_state_never_claims_coverage_it_does_not_hide() {
    let messages: Vec<Message> = (0..8)
        .map(|i| {
            make_text_message(
                if i % 2 == 0 { Role::User } else { Role::Assistant },
                &format!("parent turn {i}"),
            )
        })
        .collect();
    let provider: Arc<dyn Provider> = Arc::new(MockSummaryProvider);
    let state = build_transfer_compaction_state(provider.clone(), messages.clone(), None)
        .await
        .unwrap()
        .expect("transfer summary");
    assert_eq!(state.compacted_count, 0);
    assert!(!state.summary_text.is_empty());
    assert_eq!(state.original_turn_count, messages.len());
    assert_eq!(
        state.covers_up_to_turn, 0,
        "a transfer summary hides no turn of the new session and must not claim coverage"
    );

    let carried = build_transfer_compaction_state(provider, Vec::new(), Some(state.clone()))
        .await
        .unwrap()
        .expect("carried summary");
    assert_eq!(carried.compacted_count, 0);
    assert_eq!(carried.covers_up_to_turn, 0);

    // A child that later grows to the parent's turn count must not restore a
    // summary that duplicates every visible message.
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(&state, messages.len());
    let summary = manager.active_summary.as_ref().expect("summary stays active");
    assert_eq!(summary.covers_up_to_turn, 0);
    assert_eq!(manager.compacted_count(), 0);
}

#[test]
fn restore_resets_summary_coverage_that_hides_no_turns() {
    let state = crate::session::StoredCompactionState {
        folds: Vec::new(),
        summary_text: "legacy transfer summary".into(),
        openai_encrypted_content: None,
        // Written by transfer before the coverage fix.
        covers_up_to_turn: 6,
        original_turn_count: 6,
        compacted_count: 0,
        pins: Vec::new(),
    };
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(&state, 6);
    assert_eq!(
        manager.active_summary.as_ref().unwrap().covers_up_to_turn,
        0
    );
    assert_eq!(
        manager.active_summary.as_ref().unwrap().original_turn_count,
        6
    );

    // A real legacy boundary still hides the covered turns and keeps its count.
    let mut compacted = state.clone();
    compacted.compacted_count = 6;
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(&compacted, 6);
    assert_eq!(
        manager.active_summary.as_ref().unwrap().covers_up_to_turn,
        6
    );
}

#[path = "compaction_tests_additional_tests.rs"]
mod additional_test_new_manager;

#[test]
fn standard_compaction_disabled_by_default_config() {
    assert!(!crate::config::CompactionConfig::default().standard_enabled);
}

/// Regression: homes without a config.toml (e.g. the edge host) used to get
/// `reactive`, which hides the compress tool once standard compaction is off.
#[test]
fn default_config_uses_model_driven_so_compress_is_available() {
    assert_eq!(
        crate::config::CompactionConfig::default().mode,
        crate::config::CompactionMode::ModelDriven
    );
}
