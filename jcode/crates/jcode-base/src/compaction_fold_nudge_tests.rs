use super::*;
use crate::provider::{EventStream, Provider};
use std::sync::Arc;

#[derive(Default)]
struct FoldSummaryProvider {
    fail: bool,
    usage: jcode_provider_core::SimpleCompletionUsage,
    /// Reject prompts longer than this many characters like an over-long error.
    max_prompt_chars: Option<usize>,
    /// Reply of `complete_simple`; `None` returns the default fact sheet.
    reply: Option<String>,
    /// Prompts and system text seen by `complete_simple_with_usage`, so a test
    /// can assert what the summarizer was actually shown.
    captured: Option<Arc<std::sync::Mutex<Vec<(String, String)>>>>,
}

/// A fact sheet that clears the summary floor: over 120 chars with a path, a
/// ref and a decision with its reason.
const GOOD_FOLD_SUMMARY: &str = "The user's goal is a passing `cargo test -p jcode-base` (m00001). The run exited 101 with `error[E0308]: mismatched types` in crates/jcode-base/src/compaction/sweep.rs:71 (m00003). Decision: skip prose ranges in the sweep gate, because an extractive bullet drops the reason (m00004). Open TODO: add the regression test.";

#[async_trait::async_trait]
impl Provider for FoldSummaryProvider {
    async fn complete(
        &self,
        _: &[Message],
        _: &[crate::message::ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> Result<EventStream> {
        Ok(Box::pin(futures::stream::empty()))
    }
    fn name(&self) -> &str {
        "mock-fold"
    }
    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(FoldSummaryProvider {
            fail: self.fail,
            usage: self.usage.clone(),
            max_prompt_chars: self.max_prompt_chars,
            reply: self.reply.clone(),
            captured: self.captured.clone(),
        })
    }
    async fn complete_simple(&self, _: &str, _: &str) -> Result<String> {
        if self.fail {
            anyhow::bail!("summary model unavailable")
        }
        Ok(self
            .reply
            .clone()
            .unwrap_or_else(|| GOOD_FOLD_SUMMARY.to_string()))
    }
    async fn complete_simple_with_usage(
        &self,
        prompt: &str,
        system: &str,
    ) -> Result<(String, jcode_provider_core::SimpleCompletionUsage)> {
        if self
            .max_prompt_chars
            .is_some_and(|limit| prompt.len() > limit)
        {
            anyhow::bail!("prompt is too long: {} chars", prompt.len());
        }
        if let Some(captured) = &self.captured {
            captured
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .push((prompt.to_string(), system.to_string()));
        }
        Ok((
            self.complete_simple(prompt, system).await?,
            self.usage.clone(),
        ))
    }
}

/// `count` messages of `tokens` estimated tokens each, alternating roles.
fn history(count: usize, tokens: usize) -> Vec<Message> {
    (0..count)
        .map(|i| {
            let text = format!(
                "{:04}{}",
                i % 10_000,
                "x".repeat((tokens - 1) * CHARS_PER_TOKEN)
            );
            Message {
                role: if i % 2 == 0 {
                    Role::User
                } else {
                    Role::Assistant
                },
                content: vec![ContentBlock::Text {
                    text,
                    cache_control: None,
                }]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            }
        })
        .collect()
}

fn manager(budget: usize) -> CompactionManager {
    let mut manager = CompactionManager::new().with_budget(budget);
    manager.set_mode(crate::config::CompactionMode::ModelDriven);
    manager.compaction_config.nudge_growth_tokens = 30_000;
    manager.compaction_config.nudge_pressure = 0.60;
    manager.compaction_config.auto_fold = true;
    manager.compaction_config.auto_fold_pressure = 0.85;
    // These tests predate the 64K tail reservation and count the whole
    // history as foldable; the tail budget has its own test below.
    manager.set_fold_keep_tail_tokens(0);
    manager.token_budget = budget;
    manager
}

fn nudge(manager: &mut CompactionManager, messages: &[Message]) -> Option<String> {
    manager.prepare_context_folds(messages);
    manager.seed_restored_messages_with(messages);
    let text = manager.context_fold_nudge()?;
    // The harness commits a rendered nudge to the prompt: delivery, not
    // rendering, makes the offer outstanding (plan 5.4).
    manager.fold_nudge_delivered();
    Some(text)
}

#[test]
fn growth_gate_fires_at_30k_foldable_on_a_200k_window() {
    let mut manager = manager(200_000);
    // 20 x 2K: foldable = 14 x 2K = 28K, under the gate.
    assert!(nudge(&mut manager, &history(20, 2_000)).is_none());
    // 22 x 2K: foldable = 16 x 2K = 32K, over the gate.
    assert!(nudge(&mut manager, &history(22, 2_000)).is_some());
}

#[test]
fn growth_gate_is_flat_on_a_1m_window_but_skips_tiny_sessions() {
    let mut manager = manager(1_000_000);
    // 48K foldable, but only 0.05 of the window: skipped.
    assert!(nudge(&mut manager, &history(30, 2_000)).is_none());
    // 150K tokens (0.15 of the window), far below the 600K pressure point.
    assert!(nudge(&mut manager, &history(75, 2_000)).is_some());
}

#[test]
fn tail_keep_tokens_protect_the_newest_messages_from_candidates() {
    let mut narrow = manager(200_000);
    narrow.set_fold_keep_tail_tokens(64_000);
    // 40 x 2K = 80K tokens: the newest 64K stay verbatim, leaving 16K
    // foldable, under the 30K growth gate.
    assert!(nudge(&mut narrow, &history(40, 2_000)).is_none());
    // 80 x 2K = 160K tokens: 96K foldable, well over the gate.
    let mut wide = manager(200_000);
    wide.set_fold_keep_tail_tokens(64_000);
    let text = nudge(&mut wide, &history(80, 2_000)).unwrap();
    // The protected tail starts at m00049 (48 x 2K = 96K counted forward),
    // so no candidate may name a ref past m00048.
    for token in text.split(|c: char| !c.is_ascii_alphanumeric()) {
        if let Some(rest) = token.strip_prefix('m') {
            if let Ok(n) = rest.parse::<u32>() {
                assert!(n <= 48, "candidate names protected tail ref {token}: {text}");
            }
        }
    }
}

#[test]
fn nudge_waits_three_turns_since_the_last_one() {
    let mut manager = manager(200_000);
    let messages = history(30, 2_000);
    assert!(nudge(&mut manager, &messages).is_some());
    // Later turns bring new foldable work (a different offer), so only the
    // three-turn wait can hold the nudge back.
    let more = history(50, 2_000);
    manager.prepare_context_folds(&more);
    manager.seed_restored_messages_with(&more);
    manager.total_turns = messages.len() + 2;
    assert!(manager.context_fold_nudge().is_none());
    manager.total_turns = messages.len() + 3;
    assert!(manager.context_fold_nudge().is_some());
}

#[test]
fn pressure_backstop_fires_at_sixty_percent_without_growth() {
    // Budgets under 100K carry no system overhead, so usage is exact.
    let mut manager = manager(80_000);
    manager.compaction_config.nudge_growth_tokens = usize::MAX;
    // 0.50 of the window: no growth, no pressure.
    assert!(nudge(&mut manager, &history(20, 2_000)).is_none());
    // 0.625: pressure.
    assert!(nudge(&mut manager, &history(25, 2_000)).is_some());
}

#[test]
fn nudge_text_has_candidates_and_never_states_a_fill_ratio() {
    let mut manager = manager(200_000);
    let text = nudge(&mut manager, &history(30, 2_000)).unwrap();
    assert!(
        text.contains("m00001–m00024  24 msgs  48.0K [tool 0% | text 100%]"),
        "{text}"
    );
    for banned in [
        "filling",
        "full",
        "% used",
        "usage",
        "of the window",
        "of context",
    ] {
        assert!(!text.contains(banned), "{banned}: {text}");
    }
    // Every percent sign belongs to the tool/text split.
    assert!(text.matches('%').count() == 2 * text.matches("[tool").count());
    assert!(text.contains("Fold by need, not by percentage"));
    assert!(text.contains("mid-debug"));
}

#[test]
fn tool_heavy_candidate_reports_its_split() {
    let mut messages = history(30, 100);
    messages[2] = Message {
        role: Role::Assistant,
        content: vec![ContentBlock::ToolUse {
            id: "t".into(),
            name: "bash".into(),
            input: serde_json::json!({}),
            thought_signature: None,
        }]
        .into(),
        timestamp: None,
        tool_duration_ms: None,
    };
    messages[3] = Message {
        role: Role::User,
        content: vec![ContentBlock::ToolResult {
            tool_use_id: "t".into(),
            content: "o".repeat(200_000),
            is_error: None,
        }]
        .into(),
        timestamp: None,
        tool_duration_ms: None,
    };
    let mut manager = manager(200_000);
    let text = nudge(&mut manager, &messages).expect("growth nudge");
    assert!(text.contains("[tool 9"), "{text}");
}

#[test]
fn status_reports_candidates_and_growth() {
    let mut manager = manager(200_000);
    manager.prepare_context_folds(&history(30, 2_000));
    let status = manager.context_fold_status();
    assert_eq!(status["foldable_tokens"], 48_000);
    assert_eq!(status["tokens_since_last_fold"], 60_000);
    assert_eq!(status["candidates"][0]["start"], "m00001");
    assert_eq!(status["candidates"][0]["tokens"], 48_000);
}

#[test]
fn fold_resets_growth_and_nudge_pending() {
    let mut manager = manager(200_000);
    let messages = history(30, 2_000);
    assert!(nudge(&mut manager, &messages).is_some());
    assert!(manager.folding.nudge_pending);
    manager
        .compress_context(
            "m00001",
            "m00012",
            "Early setup and config reviewed in full: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation stays an open TODO.".into(),
        )
        .unwrap();
    assert!(!manager.folding.nudge_pending);
    assert_eq!(manager.context_fold_status()["tokens_since_last_fold"], 0);
}

#[test]
fn extractive_sweep_fold_keeps_the_model_offer_state() {
    // An extractive sweep fold is not the model answering the fold offer: it
    // must leave the pending nudge and the offered ranges standing, so the
    // model route (nudge / auto-fold / forced fold turn) still runs this turn.
    let mut manager = manager(200_000);
    let messages = history(30, 2_000);
    assert!(nudge(&mut manager, &messages).is_some());
    let offered = manager.folding.offered_ends.clone();
    assert!(manager.folding.nudge_pending);
    assert!(!offered.is_empty());

    manager
        .compress_context_with_trigger(
            "m00001",
            "m00012",
            FoldKind::Extractive,
            String::new(),
            true,
            "sweep_fold",
        )
        .expect("extractive sweep fold");
    assert!(
        manager.folding.nudge_pending,
        "a sweep fold must not cancel the pending nudge"
    );
    assert_eq!(manager.folding.offered_ends, offered);

    // A model-written fold does answer the offer and resets it.
    manager
        .compress_context(
            "m00013",
            "m00020",
            "Model fold answered the offer: src/setup.rs:12-40 keeps the config path, the decision reads it once at startup, and cache invalidation stays an open TODO.".into(),
        )
        .expect("model fold");
    assert!(!manager.folding.nudge_pending);
    assert!(manager.folding.offered_ends.is_empty());
}

#[test]
fn auto_fold_needs_a_pending_nudge_and_high_usage() {
    let mut manager = manager(80_000);
    let messages = history(36, 2_000); // 0.90
    manager.prepare_context_folds(&messages);
    manager.seed_restored_messages_with(&messages);
    assert!(manager.auto_fold_plan().is_none(), "no nudge sent yet");
    assert!(manager.context_fold_nudge().is_some());
    manager.compaction_config.auto_fold = false;
    assert!(manager.auto_fold_plan().is_none(), "switch off");
    manager.compaction_config.auto_fold = true;
    let plan = manager.auto_fold_plan().expect("plan");
    assert_eq!(plan[0].start, 0);
    assert!(plan.windows(2).all(|w| w[0].end < w[1].start));
    // Retries are rate limited.
    assert!(manager.auto_fold_plan().is_none());
}

#[test]
fn auto_fold_below_the_threshold_does_nothing() {
    let mut manager = manager(80_000);
    let messages = history(30, 2_000); // 0.75
    assert!(nudge(&mut manager, &messages).is_some());
    assert!(manager.auto_fold_plan().is_none());
}

#[tokio::test]
async fn auto_fold_folds_marks_auto_and_is_decompressible() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let before = manager.read().await.context_usage_with(&messages);
    let folded = run_auto_fold(
        &manager,
        Arc::new(FoldSummaryProvider {
            fail: false,
            ..Default::default()
        }),
    )
    .await;
    assert!(folded >= 1);
    let mut m = manager.write().await;
    let status = m.context_fold_status();
    assert_eq!(status["folds"][0]["auto"], true);
    assert_eq!(status["folds"][0]["active"], true);
    assert!(m.context_usage_with(&messages) < before);
    assert!(!m.folding.nudge_pending);
    let rendered = m.messages_for_api_with(&messages);
    assert!(rendered.len() < messages.len());
    m.decompress_context(1).unwrap();
    assert_eq!(m.messages_for_api_with(&messages).len(), messages.len());
}

#[tokio::test]
async fn auto_fold_prompt_shows_rich_range_and_retention_system_prompt() {
    // The summarizer has to see tool output past the old 500-byte cut, the exit
    // code and the error lines, and it gets the detailed retention prompt.
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let mut messages = history(36, 2_000);
    let late_fact = "late tool fact past the old 500-byte truncation: src/sweep.rs:71";
    messages[1] = Message {
        role: Role::Assistant,
        content: vec![ContentBlock::ToolUse {
            id: "c1".into(),
            name: "bash".into(),
            input: serde_json::json!({ "command": "cargo test" }),
            thought_signature: None,
        }]
        .into(),
        timestamp: None,
        tool_duration_ms: None,
    };
    messages[2] = Message {
        role: Role::User,
        content: vec![ContentBlock::ToolResult {
            tool_use_id: "c1".into(),
            content: format!("exit code: 101\n{}{late_fact}", "log line\n".repeat(120)),
            is_error: None,
        }]
        .into(),
        timestamp: None,
        tool_duration_ms: None,
    };
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let captured = Arc::new(std::sync::Mutex::new(Vec::new()));
    let folded = run_auto_fold(
        &manager,
        Arc::new(FoldSummaryProvider {
            captured: Some(captured.clone()),
            ..Default::default()
        }),
    )
    .await;
    assert!(folded >= 1);
    let prompts = captured
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let (prompt, system) = prompts.first().expect("one summary call");
    assert!(
        prompt.contains(late_fact),
        "auto-fold prompt lost the late tool fact: {prompt}"
    );
    assert!(
        system.contains("decisions with their reasons"),
        "auto-fold must use the detailed retention system prompt: {system}"
    );
    assert!(
        prompt.contains(jcode_compaction_core::voice::RETENTION_SENTENCE),
        "the per-call instruction carries the retention sentence: {prompt}"
    );
}

#[tokio::test]
async fn auto_fold_rejects_a_stub_summary() {
    // A three-word reply hides the range and keeps none of it: the auto-fold
    // path applies the same floor as the fold tool and `/compact`.
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let folded = run_auto_fold(
        &manager,
        Arc::new(FoldSummaryProvider {
            fail: false,
            reply: Some("Fixed the test.".to_string()),
            ..Default::default()
        }),
    )
    .await;
    assert_eq!(folded, 0, "a stub summary must not fold the range");
    assert!(manager.read().await.folding.folds.is_empty());
}

#[tokio::test]
async fn auto_fold_fails_open_when_the_summary_model_errors() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let folded = run_auto_fold(
        &manager,
        Arc::new(FoldSummaryProvider {
            fail: true,
            ..Default::default()
        }),
    )
    .await;
    assert_eq!(folded, 0);
    assert!(manager.read().await.folding.folds.is_empty());
}

#[test]
fn growth_nudge_uses_an_absolute_floor_on_a_1m_window() {
    // 60K foldable at 0.07 of a 1M window: worth folding, not "tiny".
    let mut manager = manager(1_000_000);
    assert!(nudge(&mut manager, &history(36, 2_000)).is_some());
}

/// Nudge, then let the model ignore it while the transcript grows.
fn ignore_nudges(
    manager: &mut CompactionManager,
    start: usize,
    step: usize,
    rounds: usize,
) -> Vec<Message> {
    let mut messages = history(start, 2_000);
    for _ in 0..rounds {
        assert!(
            nudge(manager, &messages).is_some(),
            "nudge at {}",
            messages.len()
        );
        messages = history(messages.len() + step, 2_000);
    }
    messages
}

#[test]
fn ignored_nudges_escalate_without_changing_wording() {
    let mut manager = manager(1_000_000);
    let messages = ignore_nudges(&mut manager, 40, 22, 2);
    let text = nudge(&mut manager, &messages).expect("third nudge");
    // Escalation is an internal counter (plan 5.4), so the prose stays calm.
    assert!(text.contains("efficiency nudge"), "{text}");
    assert!(!text.contains("Fold consumed ranges now"), "{text}");
    assert_eq!(manager.folding.offered_ends.len(), 3);
}

#[test]
fn ignored_nudges_trigger_auto_fold_of_old_ranges_well_below_pressure() {
    let mut manager = manager(1_000_000);
    let messages = ignore_nudges(&mut manager, 40, 22, 3);
    manager.prepare_context_folds(&messages);
    manager.seed_restored_messages_with(&messages);
    assert!(manager.context_usage_with(&messages) < 0.30);
    let plan = manager.auto_fold_plan().expect("escalated auto-fold");
    // Only ranges already offered two nudges ago are folded: recent work stays.
    let last_end = plan.last().unwrap().end;
    assert!(last_end < 62, "recent work must stay verbatim: {last_end}");
    assert_eq!(plan[0].start, 0);
}

#[test]
fn heeded_nudge_does_not_escalate() {
    let mut manager = manager(1_000_000);
    let messages = ignore_nudges(&mut manager, 40, 22, 2);
    manager.prepare_context_folds(&messages);
    manager
        .compress_context(
            "m00001",
            "m00030",
            "Work through message thirty was completed: src/setup.rs:12-40 keeps the config path, the decision is to read it once at startup, and cache invalidation stays an open TODO.".into(),
        )
        .unwrap();
    manager.seed_restored_messages_with(&messages);
    assert!(manager.auto_fold_plan().is_none());
    let more = history(messages.len() + 30, 2_000);
    let text = nudge(&mut manager, &more).expect("nudge");
    assert!(text.contains("efficiency nudge"), "{text}");
}

#[test]
fn pressure_fires_at_130k_tokens_on_a_large_window() {
    let mut manager = manager(1_000_000);
    manager.compaction_config.nudge_growth_tokens = usize::MAX;
    // 60K tokens: no pressure.
    assert!(nudge(&mut manager, &history(30, 2_000)).is_none());
    // 132K tokens (0.13 of the window): the 130K backstop fires.
    assert!(nudge(&mut manager, &history(66, 2_000)).is_some());
}

#[test]
fn auto_fold_fires_at_150k_tokens_on_a_large_window() {
    let mut manager = manager(1_000_000);
    let messages = history(80, 2_000); // 160K tokens, 0.16 of the window
    assert!(nudge(&mut manager, &messages).is_some());
    let plan = manager.auto_fold_plan().expect("150K auto-fold");
    assert!(!plan.is_empty());
}

#[test]
fn small_fold_is_allowed_under_a_large_unfolded_tail() {
    // The former payback guard refused this; folding is allowed again.
    let messages = history(60, 2_000);
    let mut roomy = manager(1_000_000);
    roomy.prepare_context_folds(&messages);
    roomy.seed_restored_messages_with(&messages);
    roomy
        .compress_context(
            "m00001",
            "m00005",
            "Early setup reviewed in full: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation stays an open TODO.".into(),
        )
        .unwrap();
}

#[tokio::test]
async fn auto_fold_records_the_summarizer_usage() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let provider = FoldSummaryProvider {
        usage: jcode_provider_core::SimpleCompletionUsage {
            resolved_model: Some("fold-model".into()),
            input_tokens: Some(12_000),
            output_tokens: Some(300),
            ..Default::default()
        },
        ..Default::default()
    };
    let folded = run_auto_fold(&manager, Arc::new(provider)).await;
    assert!(folded >= 1);
    let usage = manager.write().await.take_compaction_usage();
    assert_eq!(usage.len(), folded);
    assert_eq!(usage[0].model, "fold-model");
    assert_eq!(usage[0].input_tokens, 12_000);
    assert_eq!(usage[0].output_tokens, 300);
}

#[tokio::test]
async fn aux_summarizer_model_names_cost_when_response_omits_it() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        m.set_aux_summarizer_model(Some("aux-fold".into()));
        assert!(nudge(&mut m, &messages).is_some());
    }
    let provider = FoldSummaryProvider {
        usage: jcode_provider_core::SimpleCompletionUsage {
            input_tokens: Some(4_000),
            output_tokens: Some(120),
            ..Default::default()
        },
        ..Default::default()
    };
    let folded = run_auto_fold(&manager, Arc::new(provider)).await;
    assert!(folded >= 1);
    let usage = manager.write().await.take_compaction_usage();
    assert_eq!(usage[0].model, "aux-fold");
}

#[tokio::test]
async fn over_long_summary_prompt_retries_once_with_a_smaller_window() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    // The 30-message window is ~240K chars of prompt; half of it is ~128K.
    let provider = FoldSummaryProvider {
        max_prompt_chars: Some(150_000),
        ..Default::default()
    };
    let folded = run_auto_fold(&manager, Arc::new(provider)).await;
    assert_eq!(folded, 1);
    let m = manager.read().await;
    let fold = m
        .folding
        .folds
        .iter()
        .find(|f| f.active)
        .expect("fold committed");
    assert_eq!(fold.start, 0);
    assert_eq!(fold.end, 15, "retried with the halved window");
}

#[tokio::test]
async fn planned_ranges_are_reserved_until_the_fold_commits() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    let mut m = manager.write().await;
    assert!(nudge(&mut m, &messages).is_some());
    let plan = m.auto_fold_plan().expect("plan");
    let err = m
        .compress_context(
            &jcode_compaction_core::folding::message_ref(plan[0].start),
            &jcode_compaction_core::folding::message_ref(plan[0].end),
            "Manual summary of a range that is in flight: src/setup.rs:12-40 keeps the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
        )
        .unwrap_err();
    assert!(err.contains("being folded right now"), "{err}");
}

#[tokio::test]
async fn failed_auto_fold_releases_its_reserved_ranges() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let folded = run_auto_fold(
        &manager,
        Arc::new(FoldSummaryProvider {
            fail: true,
            ..Default::default()
        }),
    )
    .await;
    assert_eq!(folded, 0);
    let mut m = manager.write().await;
    // The retry window has passed; the same candidates must be visible again.
    m.total_turns += 3;
    let plan = m.auto_fold_plan().expect("ranges were released");
    assert_eq!(plan[0].start, 0);
}

#[tokio::test]
async fn unfolded_range_is_not_auto_folded_until_new_material_arrives() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let folded = run_auto_fold(&manager, Arc::new(FoldSummaryProvider::default())).await;
    assert!(folded >= 1);
    let mut m = manager.write().await;
    m.decompress_context(1).unwrap();
    m.total_turns = messages.len() + 8;
    assert!(m.context_fold_nudge().is_some());
    assert!(
        m.auto_fold_plan().is_none(),
        "the unfolded range must stay unfolded until new material lands after it"
    );

    let more = history(messages.len() + 20, 2_000);
    m.prepare_context_folds(&more);
    m.seed_restored_messages_with(&more);
    m.total_turns = more.len() + 8;
    assert!(m.context_fold_nudge().is_some());
    let plan = m.auto_fold_plan().expect("fold allowed after new material");
    assert!(!plan.is_empty());
}

#[tokio::test]
async fn pinned_range_is_never_auto_folded() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
        m.pin_range(0, 10).unwrap();
    }
    let _ = run_auto_fold(&manager, Arc::new(FoldSummaryProvider::default())).await;
    let m = manager.read().await;
    for fold in &m.folding.folds {
        assert!(
            fold.start > 10,
            "pinned range was auto-folded: {}..{}",
            fold.start,
            fold.end
        );
    }
}

/// Acceptance: status on a 13,800-message transcript answers well under 100 ms,
/// including the first call that computes the candidates.
#[test]
fn status_stays_under_100ms_on_a_13_800_message_transcript() {
    use std::time::{Duration, Instant};
    let messages = history(13_800, 50);
    let mut m = manager(200_000);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    m.update_observed_input_tokens(150_000);

    let cold = Instant::now();
    let status = m.context_fold_status();
    let cold = cold.elapsed();
    assert_eq!(status["message_count"], 13_800);

    let mut samples = Vec::new();
    for _ in 0..3 {
        let start = Instant::now();
        let status = m.context_fold_status();
        assert_eq!(status["message_count"], 13_800);
        samples.push(start.elapsed());
    }
    samples.sort();
    let warm = samples[1];
    eprintln!("context_fold_status on 13,800 messages: cold={cold:?} warm={warm:?}");
    assert!(
        cold < Duration::from_millis(100),
        "cold status took {cold:?} on 13,800 messages"
    );
    assert!(
        warm < Duration::from_millis(100),
        "warm status took {warm:?} on 13,800 messages"
    );
}


#[test]
fn apply_fold_ops_rejects_an_overlapping_batch_and_changes_nothing() {
    use jcode_compaction_core::folding::{FoldKind, FoldOp};
    let messages = history(40, 2_000);
    let mut m = manager(200_000);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    let before = m.context_revision();
    let overlapping = [
        FoldOp::Fold {
            start: 0,
            end: 6,
            kind: FoldKind::Model,
            summary: "First folded range kept paths and decisions: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
            auto: false,
        },
        FoldOp::Fold {
            start: 5,
            end: 12,
            kind: FoldKind::Model,
            summary: "Second folded range kept different facts twice: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
            auto: false,
        },
    ];
    let error = m.apply_fold_ops(&overlapping, "model_driven").unwrap_err();
    assert!(error.contains("overlap"), "unexpected error: {error}");
    assert!(
        error.contains("m00006") && error.contains("m00007"),
        "must name both ranges: {error}"
    );
    assert!(m.folding.folds.is_empty());
    assert_eq!(m.context_revision(), before);

    let disjoint = [
        FoldOp::Fold {
            start: 0,
            end: 6,
            kind: FoldKind::Model,
            summary: "First folded range kept paths and decisions: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
            auto: false,
        },
        FoldOp::Fold {
            start: 8,
            end: 14,
            kind: FoldKind::Model,
            summary: "Second folded range kept different facts twice: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
            auto: false,
        },
    ];
    let results = m.apply_fold_ops(&disjoint, "model_driven").unwrap();
    assert_eq!(results.len(), 2);
    assert_eq!(m.folding.folds.iter().filter(|f| f.active).count(), 2);
    assert!(m.context_revision() > before);
}

#[test]
fn extractive_fold_needs_no_summary_and_is_deterministic() {
    use jcode_compaction_core::folding::FoldKind;
    let messages = history(40, 2_000);
    let mut first = manager(200_000);
    first.prepare_context_folds(&messages);
    first.seed_restored_messages_with(&messages);
    let id = first
        .compress_context_with("m00001", "m00010", FoldKind::Extractive, String::new(), false)
        .expect("extractive fold");
    let fold = first.folding.folds.iter().find(|f| f.id == id).unwrap().clone();
    assert_eq!(fold.kind, FoldKind::Extractive);
    assert!(fold.summary.starts_with("[folds "), "summary: {}", fold.summary);

    let mut second = manager(200_000);
    second.prepare_context_folds(&messages);
    second.seed_restored_messages_with(&messages);
    second
        .compress_context_with("m00001", "m00010", FoldKind::Extractive, String::new(), false)
        .expect("extractive fold");
    let repeat = second.folding.folds.iter().find(|f| f.id == id).unwrap().clone();
    assert_eq!(fold.summary, repeat.summary);
}

#[test]
fn fold_event_reports_pre_post_and_tokens_saved() {
    use jcode_compaction_core::folding::FoldKind;
    let messages = history(40, 2_000);
    let mut m = manager(200_000);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    m.compress_context_with(
        "m00001",
        "m00010",
        FoldKind::Model,
        "Folded summary keeps the build path and decisions: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
        false,
    )
    .expect("model fold");
    let event = m.take_compaction_event().expect("fold event");
    let pre = event.pre_tokens.expect("pre_tokens");
    let post = event.post_tokens.expect("post_tokens");
    assert!(pre > post, "pre {pre} must exceed post {post}");
    assert!(post > 0, "post_tokens must stay non-zero");
    assert_eq!(event.tokens_saved, Some(pre - post));
    assert!(event.messages_compacted.unwrap_or(0) >= 10);
    assert!(event.active_messages.unwrap_or(0) > 0);
}

#[test]
fn supersede_needs_a_thirty_percent_cut_and_keeps_the_old_folds() {
    use jcode_compaction_core::folding::FoldKind;
    let messages = history(40, 2_000);
    let mut m = manager(200_000);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    let first = m
        .compress_context(
            "m00002",
            "m00007",
            "Folded range kept the build path and decisions A: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
        )
        .unwrap();
    let second = m
        .compress_context(
            "m00008",
            "m00013",
            "Folded range kept the test command and decisions B: src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation is an open TODO.".into(),
        )
        .unwrap();

    let too_big = "B".repeat(900);
    let error = m
        .supersede_folds("m00002", "m00013", FoldKind::Model, too_big)
        .unwrap_err();
    assert!(error.contains("30%"), "unexpected error: {error}");
    assert_eq!(m.folding.folds.iter().filter(|f| f.active).count(), 2);

    let merged = m
        .supersede_folds(
            "m00002",
            "m00013",
            FoldKind::Model,
            "Merged: build and test paths with decisions A and B, src/setup.rs:12-40 holds the config path, the decision is to read it once at startup, and cache invalidation stays an open TODO.".into(),
        )
        .expect("consolidate");
    let active: Vec<_> = m.folding.folds.iter().filter(|f| f.active).collect();
    assert_eq!(active.len(), 1);
    assert_eq!(active[0].id, merged);
    for id in [first, second] {
        let old = m.folding.folds.iter().find(|f| f.id == id).unwrap();
        assert!(!old.active);
        assert_eq!(old.superseded_by, Some(merged));
    }
}

/// A model-written fold summary long enough that a contiguous group of them
/// clears the consolidation minimum visible span.
fn long_fact_summary(fact: &str) -> String {
    let filler = "Context: src/setup.rs:12-40 keeps the config path; the decision reads it once at startup and cache invalidation stays an open TODO. ";
    let mut text = format!("{fact} ");
    while text.len() < 2_600 {
        text.push_str(filler);
    }
    text
}

#[tokio::test]
async fn model_consolidation_keeps_the_child_summaries_facts() {
    // The consolidation passes the child summaries to the model verbatim and
    // commits its merged summary; the child summaries stay in the fold tree so
    // nothing the model wrote becomes unreadable.
    use jcode_compaction_core::folding::FoldKind;
    let messages = history(60, 2_000);
    let mut m = manager(200_000);
    m.set_context_cap_override(Some(200_000));
    m.compaction_config.sweep_consolidate_summary_tokens = 1;
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    let facts = [
        "Requirement: automatic compaction must keep the facts in practice.",
        "Decision: skip prose ranges in the sweep gate, because an extractive bullet drops the reason.",
        "Failure: error[E0308]: mismatched types at crates/jcode-base/src/compaction/sweep.rs:71.",
    ];
    let spans = [
        ("m00001", "m00009"),
        ("m00010", "m00018"),
        ("m00019", "m00027"),
        ("m00028", "m00036"),
        ("m00037", "m00045"),
    ];
    let mut ids = Vec::new();
    for (index, (start, end)) in spans.into_iter().enumerate() {
        ids.push(
            m.compress_context_with(
                start,
                end,
                FoldKind::Model,
                long_fact_summary(facts[index % facts.len()]),
                true,
            )
            .expect("model fold"),
        );
    }

    let decision = m.sweep_gate(&messages, 200_000, 8_192, true);
    assert!(decision.is_consolidate_now(), "{decision:?}");
    let group = m.consolidation_group(&decision).expect("consolidation group");
    assert_eq!(group.folds.len(), 4);
    for fact in facts {
        assert!(
            group.folds.iter().any(|fold| fold.summary.contains(fact)),
            "the group must carry the child summary holding {fact:?}"
        );
    }

    let merged = format!(
        "{} (m00001). {} (m00004). {} (m00007). Open TODO: add the regression test.",
        facts[0], facts[1], facts[2]
    );
    let captured = Arc::new(std::sync::Mutex::new(Vec::new()));
    let provider: Arc<dyn Provider> = Arc::new(FoldSummaryProvider {
        reply: Some(merged),
        captured: Some(captured.clone()),
        ..Default::default()
    });
    let text = summarize_consolidation(&provider, &group.folds, 40_000, None)
        .await
        .expect("model consolidation");
    {
        let prompts = captured
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let (prompt, system) = prompts.first().expect("one consolidation call");
        assert!(prompt.contains("consolidating fold summaries"), "{prompt}");
        for fact in facts {
            assert!(
                prompt.contains(fact),
                "the summarizer must see the child fact {fact:?}: {prompt}"
            );
        }
        assert!(
            system.contains("decisions with their reasons"),
            "the consolidation uses the detailed retention prompt: {system}"
        );
    }

    let merged_commits = m
        .commit_consolidation_with(&decision, FoldKind::Model, text.clone())
        .expect("commit model consolidation");
    assert_eq!(merged_commits, 1);
    let active: Vec<_> = m.folding.folds.iter().filter(|f| f.active).collect();
    // The newest fold of the run is never merged, so it stays active alongside
    // the replacement summary.
    assert_eq!(active.len(), 2);
    let merged_fold = active
        .iter()
        .find(|fold| !ids.contains(&fold.id))
        .expect("the replacement fold");
    assert_eq!(merged_fold.kind, FoldKind::Model);
    assert_eq!(merged_fold.start, 0);
    assert_eq!(merged_fold.end, ids.len().min(4) * 9 - 1);
    for fact in facts {
        assert!(
            merged_fold.summary.contains(fact),
            "the merged summary lost {fact:?}: {}",
            merged_fold.summary
        );
    }
    // Every merged child goes inactive and keeps its summary text for recall;
    // the newest fold was not part of the group and stays active.
    for id in &ids[..ids.len() - 1] {
        let old = m.folding.folds.iter().find(|f| f.id == *id).unwrap();
        assert!(!old.active, "child fold {id} must stay inactive");
        assert!(
            facts.iter().any(|fact| old.summary.contains(fact)),
            "child fold {id} keeps its summary text for recall"
        );
    }
    let newest = m
        .folding
        .folds
        .iter()
        .find(|f| f.id == *ids.last().unwrap())
        .unwrap();
    assert!(newest.active, "the newest fold stays active");
}

#[test]
fn pinned_fold_range_keeps_the_gate_from_consolidating() {
    // A contiguous run of active folds would consolidate, but a pin over one
    // of them means its summary must stay where the user put it.
    let messages = history(60, 2_000);
    let mut m = manager(200_000);
    // Pin the cap so a global config reload from another test cannot shrink
    // the window under this gate call.
    m.set_context_cap_override(Some(200_000));
    m.compaction_config.sweep_consolidate_summary_tokens = 1;
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    for (start, end) in [
        ("m00001", "m00009"),
        ("m00010", "m00018"),
        ("m00019", "m00027"),
        ("m00028", "m00036"),
        ("m00037", "m00045"),
    ] {
        m.compress_context_with(
            start,
            end,
            jcode_compaction_core::folding::FoldKind::Extractive,
            String::new(),
            true,
        )
        .expect("extractive fold");
    }
    let decision = m.sweep_gate(&messages, 200_000, 8_192, true);
    assert!(
        decision.is_consolidate_now(),
        "expected consolidation to be offered: {decision:?}"
    );

    m.pin_range(0, 8).unwrap();
    let decision = m.sweep_gate(&messages, 200_000, 8_192, true);
    assert!(
        !decision.is_consolidate_now(),
        "a pinned fold must not be consolidated away: {decision:?}"
    );

    // Unpinning restores the offer.
    m.unpin_range(0, 8);
    let decision = m.sweep_gate(&messages, 200_000, 8_192, true);
    assert!(decision.is_consolidate_now(), "{decision:?}");
}

#[test]
fn consolidation_waits_for_a_turn_boundary() {
    // A consolidation rewrites the prefix like any other fold, so it never runs
    // while a tool call is still open.
    let messages = history(60, 2_000);
    let mut m = manager(200_000);
    m.set_context_cap_override(Some(200_000));
    m.compaction_config.sweep_consolidate_summary_tokens = 1;
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    for (start, end) in [
        ("m00001", "m00009"),
        ("m00010", "m00018"),
        ("m00019", "m00027"),
        ("m00028", "m00036"),
        ("m00037", "m00045"),
    ] {
        m.compress_context_with(
            start,
            end,
            jcode_compaction_core::folding::FoldKind::Extractive,
            String::new(),
            true,
        )
        .expect("extractive fold");
    }
    let mid_loop = m.sweep_gate(&messages, 200_000, 8_192, false);
    assert!(!mid_loop.is_consolidate_now(), "{mid_loop:?}");
    let boundary = m.sweep_gate(&messages, 200_000, 8_192, true);
    assert!(boundary.is_consolidate_now(), "{boundary:?}");
}

#[test]
fn hard_overflow_still_folds_when_every_candidate_is_in_the_protected_tail() {
    // Six oversized recent messages occupy the whole candidate window, so the
    // normal sweep has nothing to fold while the prompt is over the ceiling.
    let messages = history(6, 40_000);
    let mut m = manager(200_000);
    m.set_context_cap_override(Some(200_000));
    m.set_fold_keep_tail_tokens(64_000);
    assert!(
        m.current_candidates(usize::MAX).is_empty(),
        "the setup must leave no normal candidate"
    );
    let decision = m.sweep_gate(&messages, 200_000, 8_192, true);
    match &decision {
        SweepDecision::FoldNow { ranges, overflow, .. } => {
            assert!(overflow, "{decision:?}");
            assert!(!ranges.is_empty(), "{decision:?}");
        }
        other => panic!("expected the tail backstop to fold: {other:?}"),
    }
    let before = m.context_usage_with(&messages);
    m.commit_sweep(&decision).expect("commit the tail fold");
    assert!(
        m.context_usage_with(&messages) < before,
        "the tail fold must shrink the prompt"
    );
}

#[test]
fn pins_survive_a_persisted_state_round_trip() {
    let messages = history(40, 2_000);
    let mut m = manager(200_000);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    m.pin_refs("m00001", "m00005").unwrap();
    let state = m.persisted_state().expect("pins are persisted state");
    assert_eq!(state.pins, vec![(0, 4)]);

    let mut restored = manager(200_000);
    restored.restore_persisted_state_with(&state, &messages);
    restored.prepare_context_folds(&messages);
    assert_eq!(restored.persisted_state().unwrap().pins, vec![(0, 4)]);
    assert!(restored.persisted_state_matches(Some(&state)));
    assert_eq!(
        restored.context_fold_status()["pinned"],
        serde_json::json!([{"start": "m00001", "end": "m00005"}])
    );

    restored.unpin_refs("m00001", "m00005").unwrap();
    assert!(restored.persisted_state().is_none());
    assert!(!restored.persisted_state_matches(Some(&state)));
}

#[test]
fn candidates_and_the_first_foldable_ref_answer_the_fold_tool() {
    let messages = history(40, 2_000);
    let mut m = manager(200_000);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    assert_eq!(m.first_foldable_ref(), "m00001");
    let all = m.current_candidates(usize::MAX);
    assert!(!all.is_empty());
    assert_eq!(all[0].start, 0);
    assert_eq!(m.current_candidates(1).len(), 1);

    m.compacted_count = 4;
    assert_eq!(m.first_foldable_ref(), "m00005");
}


#[test]
fn small_sweep_ceilings_fold_a_long_window_and_commit_sweep_commits() {
    // `/autocompact soft 1000` and `hard 2000` are the knobs the gate reads: on a
    // 1M routed window the model limit would never trip, so only the ceilings can
    // make the 80K prompt overflow.
    let messages = history(40, 2_000);
    let mut m = manager(1_000_000);
    m.set_context_cap_override(Some(1_000_000));
    m.compaction_config.sweep_soft_limit_tokens = 1_000;
    m.compaction_config.sweep_hard_limit_tokens = 2_000;
    m.set_fold_keep_tail_tokens(0);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);

    let decision = m.sweep_gate(&messages, 1_000_000, 8_192, true);
    match &decision {
        SweepDecision::FoldNow {
            ranges, overflow, ..
        } => {
            assert!(*overflow, "the 2K hard ceiling overflows: {decision:?}");
            assert!(!ranges.is_empty(), "{decision:?}");
        }
        other => panic!("expected fold_now under the small ceilings: {other:?}"),
    }

    let before = m.context_usage_with(&messages);
    let folded = m.commit_sweep(&decision).expect("commit the ceiling sweep");
    assert!(folded > 0, "commit_sweep must fold at least one range");
    assert!(
        m.context_usage_with(&messages) < before,
        "the sweep fold must shrink the prompt"
    );
    assert_eq!(m.calls_since_last_fold, 0);
    assert!(
        m.folds().iter().any(|fold| fold.active),
        "the committed sweep leaves active folds"
    );
}

#[test]
fn extractive_consolidation_commit_merges_the_oldest_fold_group() {
    // The automatic consolidate path (no model call) supersedes the oldest
    // contiguous fold group and leaves the newest fold alone.
    use jcode_compaction_core::folding::FoldKind;
    let messages = history(60, 2_000);
    let mut m = manager(200_000);
    m.set_context_cap_override(Some(200_000));
    m.compaction_config.sweep_consolidate_summary_tokens = 1;
    m.set_fold_keep_tail_tokens(0);
    m.prepare_context_folds(&messages);
    m.seed_restored_messages_with(&messages);
    let mut ids = Vec::new();
    for (start, end) in [
        ("m00001", "m00009"),
        ("m00010", "m00018"),
        ("m00019", "m00027"),
        ("m00028", "m00036"),
        ("m00037", "m00045"),
    ] {
        ids.push(
            m.compress_context_with(start, end, FoldKind::Extractive, String::new(), true)
                .expect("extractive fold"),
        );
    }

    let decision = m.sweep_gate(&messages, 200_000, 8_192, true);
    assert!(decision.is_consolidate_now(), "{decision:?}");
    let before = m.context_usage_with(&messages);
    let committed = m
        .commit_consolidation(&decision)
        .expect("commit the extractive consolidation");
    assert_eq!(committed, 1);

    let active: Vec<_> = m.folds().iter().filter(|fold| fold.active).collect();
    // Four oldest folds merged into one summary; the newest stays active.
    assert_eq!(active.len(), 2, "active folds after consolidation: {active:?}");
    let merged = active
        .iter()
        .find(|fold| !ids.contains(&fold.id))
        .expect("the replacement fold");
    assert_eq!(merged.kind, FoldKind::Extractive);
    assert_eq!(merged.start, 0);
    assert!(!merged.summary.is_empty(), "the merged summary must carry text");
    assert_eq!(merged.children.len(), 4, "{merged:?}");
    for id in &ids[..ids.len() - 1] {
        let old = m.folds().iter().find(|fold| fold.id == *id).unwrap();
        assert!(!old.active, "child fold {id} goes inactive");
        assert_eq!(old.superseded_by, Some(merged.id));
    }
    let newest = m
        .folds()
        .iter()
        .find(|fold| Some(fold.id) == ids.last().copied())
        .unwrap();
    assert!(newest.active, "the newest fold is never merged");
    assert!(
        m.context_usage_with(&messages) <= before,
        "consolidation never grows the context"
    );
}
