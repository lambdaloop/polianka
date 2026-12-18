use super::*;
use crate::provider::{EventStream, Provider};
use std::sync::Arc;

struct FoldSummaryProvider {
    fail: bool,
}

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
        Arc::new(FoldSummaryProvider { fail: self.fail })
    }
    async fn complete_simple(&self, _: &str, _: &str) -> Result<String> {
        if self.fail {
            anyhow::bail!("summary model unavailable")
        }
        Ok("Auto summary: paths and decisions kept.".into())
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
    manager.compaction_config.nudge_growth_tokens = 40_000;
    manager.compaction_config.nudge_pressure = 0.60;
    manager.compaction_config.auto_fold = true;
    manager.compaction_config.auto_fold_pressure = 0.85;
    manager.token_budget = budget;
    manager
}

fn nudge(manager: &mut CompactionManager, messages: &[Message]) -> Option<String> {
    manager.prepare_context_folds(messages);
    manager.seed_restored_messages_with(messages);
    manager.context_fold_nudge()
}

#[test]
fn growth_gate_fires_at_40k_foldable_on_a_200k_window() {
    let mut manager = manager(200_000);
    // 20 x 2K: foldable = 14 x 2K = 28K, under the gate.
    assert!(nudge(&mut manager, &history(20, 2_000)).is_none());
    // 30 x 2K: foldable = 24 x 2K = 48K, usage 0.30.
    let text = nudge(&mut manager, &history(30, 2_000)).expect("growth nudge");
    assert!(text.contains("efficiency nudge"));
    // Baseline moved: a few more messages do not nudge again.
    assert!(nudge(&mut manager, &history(36, 2_000)).is_none());
    // 40K more foldable tokens do.
    assert!(nudge(&mut manager, &history(56, 2_000)).is_some());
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
fn nudge_waits_three_turns_since_the_last_one() {
    let mut manager = manager(200_000);
    let messages = history(30, 2_000);
    assert!(nudge(&mut manager, &messages).is_some());
    manager.folding.nudge_baseline = 0;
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
            "Early setup and config reviewed in full.".into(),
        )
        .unwrap();
    assert!(!manager.folding.nudge_pending);
    assert_eq!(manager.context_fold_status()["tokens_since_last_fold"], 0);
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
    let folded = run_auto_fold(&manager, Arc::new(FoldSummaryProvider { fail: false })).await;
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
async fn auto_fold_fails_open_when_the_summary_model_errors() {
    let manager = Arc::new(tokio::sync::RwLock::new(manager(80_000)));
    let messages = history(36, 2_000);
    {
        let mut m = manager.write().await;
        assert!(nudge(&mut m, &messages).is_some());
    }
    let folded = run_auto_fold(&manager, Arc::new(FoldSummaryProvider { fail: true })).await;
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
fn ignored_nudges_escalate_wording() {
    let mut manager = manager(1_000_000);
    let messages = ignore_nudges(&mut manager, 40, 22, 2);
    let text = nudge(&mut manager, &messages).expect("third nudge");
    assert!(text.contains("Fold consumed ranges now"), "{text}");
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
            "Work through message thirty was completed.".into(),
        )
        .unwrap();
    manager.seed_restored_messages_with(&messages);
    assert!(manager.auto_fold_plan().is_none());
    let more = history(messages.len() + 30, 2_000);
    let text = nudge(&mut manager, &more).expect("nudge");
    assert!(text.contains("efficiency nudge"), "{text}");
}

#[test]
fn fold_that_recaches_more_than_it_hides_is_refused_until_the_window_fills() {
    let messages = history(60, 2_000);
    let mut roomy = manager(1_000_000);
    roomy.prepare_context_folds(&messages);
    roomy.seed_restored_messages_with(&messages);
    // 5 messages (10K) under a ~110K unfolded tail: the cache rewrite costs more.
    let err = roomy
        .compress_context("m00001", "m00005", "Early setup reviewed in full.".into())
        .unwrap_err();
    assert!(err.starts_with("Not folded"), "{err}");
    assert!(err.contains("Extend the end toward"), "{err}");
    assert!(roomy.folding.folds.is_empty());
    // Covering most of the consumed history pays back.
    roomy
        .compress_context(
            "m00001",
            "m00040",
            "Work through message forty done.".into(),
        )
        .unwrap();

    // Near the window limit any fold is allowed.
    let mut full = manager(150_000);
    full.prepare_context_folds(&messages);
    full.seed_restored_messages_with(&messages);
    assert!(full.context_usage_with(&messages) >= 0.60);
    full.compress_context("m00001", "m00005", "Early setup reviewed in full.".into())
        .unwrap();
}
