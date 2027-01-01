use super::*;
use jcode_compaction_core::folding::{self, ContextFold, FoldRenderer};

#[derive(Default)]
pub(super) struct FoldingState {
    pub folds: Vec<ContextFold>,
    history: Vec<Message>,
    prefix_chars: Vec<usize>,
    renderer: FoldRenderer,
    /// `total_turns` at the last nudge.
    last_nudge: usize,
    /// Messages before this ordinal were already offered at the last nudge.
    pub(in crate::compaction) nudge_baseline: usize,
    /// Transcript length at the last fold. Growth is counted from here.
    fold_baseline: usize,
    /// A nudge went out and the model has not folded since.
    pub(in crate::compaction) nudge_pending: bool,
    /// `total_turns` at the last auto-fold attempt, to rate-limit retries.
    last_auto_attempt: Option<usize>,
    /// `foldable_end` at each nudge since the last fold. Its length counts
    /// nudges the model ignored, and it bounds what an escalated auto-fold may
    /// touch: only ranges the model was offered repeatedly.
    offered_ends: Vec<usize>,
}

/// A range the harness will fold itself, with the prompt that summarises it.
#[derive(Debug, Clone)]
pub struct AutoFoldRange {
    pub start: usize,
    pub end: usize,
    pub prompt: String,
}

const NUDGE_MIN_USAGE: f32 = 0.10;
/// On large windows `NUDGE_MIN_USAGE` alone waits too long (100K on 1M), so a
/// context this large always qualifies.
const NUDGE_MIN_CONTEXT_TOKENS: usize = 80_000;
/// Unheeded nudges before the wording turns urgent.
const ESCALATE_WORDING_AFTER: usize = 2;
/// Unheeded nudges before the harness folds old offered ranges itself,
/// regardless of window pressure.
const ESCALATE_AUTO_FOLD_AFTER: usize = 3;
const NUDGE_MIN_TURNS: usize = 3;
const PRESSURE_MIN_TURNS: usize = 8;
const AUTO_FOLD_MAX_RANGES: usize = 4;
const AUTO_FOLD_RETRY_TURNS: usize = 3;
const AUTO_FOLD_TARGET_USAGE: f32 = 0.60;
/// Absolute context size at which the nudge fires regardless of growth, so a
/// session stays under the 150K target even on a large window. The fraction
/// `nudge_pressure` still caps this for small windows.
const PRESSURE_TOKENS: usize = 130_000;
/// Absolute context size at which auto-fold runs, ahead of `auto_fold_pressure`
/// on large windows.
const AUTO_FOLD_TOKENS: usize = 150_000;
/// Auto-fold folds down to this absolute size (capped by
/// `AUTO_FOLD_TARGET_USAGE` on small windows).
const AUTO_FOLD_TARGET_TOKENS: usize = 100_000;

impl CompactionManager {
    pub(super) fn restore_context_folds(&mut self, state: &crate::session::StoredCompactionState) {
        self.folding = FoldingState::default();
        self.folding.folds.clone_from(&state.folds);
        self.folding.folds.sort_unstable_by_key(|fold| fold.start);
        let mut next = 0;
        self.folding.folds.retain(|fold| {
            // Do not judge the range here: a provisional agent seeds while its
            // transcript is still a single placeholder message, so every fold
            // looked out of range and was dropped. `prepare_context_folds`
            // prunes folds that no longer fit the real transcript.
            if fold.start > fold.end || (fold.active && fold.start < next) {
                return false;
            }
            if fold.active {
                next = fold.end + 1;
            }
            true
        });
    }

    /// Refresh only appended payloads. Session reseeds clear this derived cache.
    pub fn prepare_context_folds(&mut self, messages: &[Message]) {
        if self.mode != crate::config::CompactionMode::ModelDriven && self.folding.folds.is_empty()
        {
            return;
        }
        let state = &mut self.folding;
        let len = state.history.len();
        if len > messages.len()
            || (len > 0
                && !state.history[len - 1]
                    .content
                    .shares_storage_with(&messages[len - 1].content))
        {
            state.history.clear();
            state.prefix_chars.clear();
            state.renderer.clear();
        }
        if state.prefix_chars.is_empty() {
            state.prefix_chars.push(0);
        }
        for message in &messages[state.history.len()..] {
            state.prefix_chars.push(
                state
                    .prefix_chars
                    .last()
                    .copied()
                    .unwrap_or(0)
                    .saturating_add(message_char_count(message)),
            );
            state.history.push(message.clone());
        }
        state.folds.retain(|f| f.end < messages.len());
    }

    pub(super) fn folded_chars_saved(&self) -> usize {
        self.folding
            .folds
            .iter()
            .filter(|f| f.active && f.start >= self.compacted_count)
            .map(|f| {
                let prefix = &self.folding.prefix_chars;
                prefix
                    .get(f.end + 1)
                    .zip(prefix.get(f.start))
                    .map(|(end, start)| {
                        end.saturating_sub(*start)
                            .saturating_sub(f.summary.len() + 128)
                    })
                    .unwrap_or(0)
            })
            .sum()
    }

    pub fn compress_context(
        &mut self,
        start: &str,
        end: &str,
        summary: String,
    ) -> Result<u64, String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        let start = folding::parse_ref(start)?;
        let end = folding::parse_ref(end)?;
        if start < self.compacted_count {
            return Err(format!(
                "Range starts behind the summary boundary. Start at {} or later.",
                folding::message_ref(self.compacted_count)
            ));
        }
        let id = folding::compress(
            &mut self.folding.folds,
            &self.folding.history,
            start,
            end,
            self.compacted_count,
            summary,
        )?;
        self.fold_changed("model_driven");
        Ok(id)
    }

    /// Messages a stored fold replaces, after the core widened the range.
    pub fn fold_message_count(&self, fold_id: u64) -> Option<usize> {
        self.folding
            .folds
            .iter()
            .find(|f| f.id == fold_id)
            .map(|f| f.end - f.start + 1)
    }

    pub fn decompress_context(&mut self, fold_id: u64) -> Result<(), String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        let index = self
            .folding
            .folds
            .iter()
            .position(|f| f.id == fold_id && f.active)
            .ok_or("Active fold not found")?;
        let fold = &self.folding.folds[index];
        if fold.start < self.compacted_count {
            return Err("Fold is behind the emergency compaction boundary. Use conversation_search to retrieve originals.".into());
        }
        self.folding.folds[index].active = false;
        if self.token_estimate_with(&self.folding.history) as f32
            >= self.token_budget as f32 * CRITICAL_THRESHOLD
        {
            self.folding.folds[index].active = true;
            return Err("Restoring this fold would exceed the context budget. Fold other history first or use conversation_search to retrieve a smaller excerpt.".into());
        }
        self.fold_changed("decompress");
        Ok(())
    }

    /// Record a provider-reported prompt size, calibrating the character
    /// estimate against the manager's own transcript snapshot. Used when the
    /// caller has no message slice (stream usage arrives between turns).
    pub fn observe_input_tokens_from_snapshot(&mut self, tokens: u64) {
        if tokens > 0 && !self.folding.history.is_empty() {
            let raw = self.raw_token_estimate_with(&self.folding.history);
            self.estimate_calibration = next_calibration(self.estimate_calibration, tokens, raw);
        }
        self.observed_input_tokens = Some(tokens);
        self.observed_revision = self.context_revision;
    }

    fn fold_changed(&mut self, trigger: &str) {
        self.observed_input_tokens = None;
        self.bump_context_revision();
        if trigger != "decompress" {
            self.folding.fold_baseline = self.folding.history.len();
            self.folding.nudge_baseline = self.folding.history.len();
            self.folding.nudge_pending = false;
            self.folding.offered_ends.clear();
        }
        self.last_compaction = Some(CompactionEvent {
            trigger: trigger.into(),
            pre_tokens: None,
            post_tokens: None,
            tokens_saved: None,
            duration_ms: Some(0),
            messages_dropped: None,
            messages_compacted: None,
            summary_chars: Some(
                self.folding
                    .folds
                    .iter()
                    .filter(|f| f.active)
                    .map(|f| f.summary.len())
                    .sum(),
            ),
            active_messages: None,
        });
    }

    fn foldable_end(&self) -> usize {
        self.folding
            .history
            .len()
            .saturating_sub(folding::KEEP_RECENT_MESSAGES)
    }

    fn foldable_floor(&self) -> usize {
        self.compacted_count
    }

    /// Foldable tokens added since the last nudge or fold.
    fn foldable_growth_tokens(&self) -> usize {
        let from = self
            .foldable_floor()
            .max(self.folding.nudge_baseline)
            .max(self.folding.fold_baseline);
        folding::unfolded_chars(
            &self.folding.history,
            &self.folding.folds,
            from,
            self.foldable_end(),
        ) / CHARS_PER_TOKEN
    }

    pub fn context_fold_status(&self) -> serde_json::Value {
        let history = &self.folding.history;
        let candidates = folding::foldable_candidates(
            history,
            &self.folding.folds,
            self.foldable_floor(),
            self.foldable_end(),
            folding::MIN_CANDIDATE_TOKENS,
        );
        let foldable = folding::unfolded_chars(
            history,
            &self.folding.folds,
            self.foldable_floor(),
            self.foldable_end(),
        ) / CHARS_PER_TOKEN;
        let since_fold = folding::unfolded_chars(
            history,
            &self.folding.folds,
            self.foldable_floor().max(self.folding.fold_baseline),
            history.len(),
        ) / CHARS_PER_TOKEN;
        serde_json::json!({"mode":self.mode.as_str(), "message_count":history.len(),
            "first_ref":folding::message_ref(self.compacted_count),
            "context_budget":self.token_budget, "estimated_tokens":self.token_estimate_with(history),
            "foldable_tokens":foldable, "tokens_since_last_fold":since_fold,
            "candidates":candidates.iter().map(|c| serde_json::json!({"start":folding::message_ref(c.start),"end":folding::message_ref(c.end),
                "messages":c.msgs(),"tokens":c.tokens,"tool_percent":c.tool_percent()})).collect::<Vec<_>>(),
            "folds":self.folding.folds.iter().map(|f| serde_json::json!({"id":f.id,"start":folding::message_ref(f.start),"end":folding::message_ref(f.end),"active":f.active,"auto":f.auto})).collect::<Vec<_>>()})
    }

    /// A persisted reminder keeps the prefix append-only between fold mutations.
    ///
    /// Fires when enough foldable output piled up since the last nudge or fold
    /// (window-independent), or, as a backstop, when the window is filling.
    pub fn context_fold_nudge(&mut self) -> Option<String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return None;
        }
        let count = self.total_turns;
        if self.folding.last_nudge > count {
            self.folding.last_nudge = 0;
        }
        let since = count - self.folding.last_nudge;
        let usage = self.context_usage_with(&self.folding.history);
        let growth = self.foldable_growth_tokens();
        let cfg = &self.compaction_config;
        let min_usage =
            NUDGE_MIN_USAGE.min(NUDGE_MIN_CONTEXT_TOKENS as f32 / self.token_budget.max(1) as f32);
        let estimated_tokens = self.token_estimate_with(&self.folding.history);
        let growth_fire =
            growth >= cfg.nudge_growth_tokens && usage >= min_usage && since >= NUDGE_MIN_TURNS;
        // 130K tokens (or the fraction on small windows) always fires, so the
        // session does not drift past 150K while waiting for enough growth.
        let pressure_fire = (usage >= cfg.nudge_pressure || estimated_tokens >= PRESSURE_TOKENS)
            && since >= PRESSURE_MIN_TURNS;
        if !growth_fire && !pressure_fire {
            return None;
        }
        let candidates = folding::foldable_candidates(
            &self.folding.history,
            &self.folding.folds,
            self.foldable_floor(),
            self.foldable_end(),
            folding::MIN_CANDIDATE_TOKENS,
        );
        if candidates.is_empty() && !pressure_fire {
            return None;
        }
        let urgent = usage >= cfg.auto_fold_pressure
            || self.folding.offered_ends.len() >= ESCALATE_WORDING_AFTER;
        let text = folding::render_nudge(&candidates, growth, urgent);
        self.folding.last_nudge = count;
        self.folding.nudge_baseline = self.foldable_end();
        self.folding.nudge_pending = true;
        self.folding.offered_ends.push(self.foldable_end());
        Some(text)
    }

    /// Ranges to fold without the model. Two triggers:
    /// - pressure: nudged, did not fold, window nearly full. Oldest first, only
    ///   as much as needed.
    /// - escalation: `ESCALATE_AUTO_FOLD_AFTER` nudges ignored. Folds, in one
    ///   batch, only what at least two nudges already offered, so recent work
    ///   stays verbatim and the prompt cache is invalidated once.
    pub fn auto_fold_plan(&mut self) -> Option<Vec<AutoFoldRange>> {
        if self.mode != crate::config::CompactionMode::ModelDriven
            || !self.compaction_config.auto_fold
        {
            return None;
        }
        if !self.folding.nudge_pending {
            return None;
        }
        let usage = self.context_usage_with(&self.folding.history);
        let offered = &self.folding.offered_ends;
        let escalated = offered.len() >= ESCALATE_AUTO_FOLD_AFTER;
        let estimated_tokens = self.token_estimate_with(&self.folding.history);
        let pressure = usage >= self.compaction_config.auto_fold_pressure
            || estimated_tokens >= AUTO_FOLD_TOKENS;
        if !pressure && !escalated {
            return None;
        }
        let count = self.total_turns;
        if self
            .folding
            .last_auto_attempt
            .is_some_and(|at| at <= count && count - at < AUTO_FOLD_RETRY_TURNS)
        {
            return None;
        }
        // When escalated, only ranges offered by at least two nudges may be
        // folded, even under pressure: recent work stays verbatim. Pressure
        // alone may fold up to the foldable end.
        let end = if escalated {
            offered[offered.len() - 2].min(self.foldable_end())
        } else {
            self.foldable_end()
        };
        let candidates = folding::foldable_candidates(
            &self.folding.history,
            &self.folding.folds,
            self.foldable_floor(),
            end,
            folding::MIN_CANDIDATE_TOKENS,
        );
        if candidates.is_empty() {
            return None;
        }
        self.folding.last_auto_attempt = Some(count);
        let excess = if pressure {
            let target = AUTO_FOLD_TARGET_TOKENS
                .min((AUTO_FOLD_TARGET_USAGE * self.token_budget as f32) as usize);
            estimated_tokens.saturating_sub(target)
        } else {
            usize::MAX
        };
        let max_chars = self.provider_prompt_limit_chars();
        let (mut plan, mut freed) = (Vec::new(), 0usize);
        for c in candidates {
            if plan.len() >= AUTO_FOLD_MAX_RANGES || freed >= excess && !plan.is_empty() {
                break;
            }
            let prompt = folding::build_fold_summary_prompt(
                &self.folding.history[c.start..=c.end],
                max_chars,
            );
            freed += c.tokens * 9 / 10;
            plan.push(AutoFoldRange {
                start: c.start,
                end: c.end,
                prompt,
            });
        }
        Some(plan)
    }

    fn provider_prompt_limit_chars(&self) -> usize {
        self.token_budget.saturating_sub(4000).max(8000) * CHARS_PER_TOKEN
    }

    /// Apply a summary written by the harness. Same invariants as `compress_context`.
    pub fn apply_auto_fold(
        &mut self,
        start: usize,
        end: usize,
        summary: String,
    ) -> Result<u64, String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        if start < self.compacted_count {
            return Err("Range is behind the summary boundary".into());
        }
        let id = folding::compress(
            &mut self.folding.folds,
            &self.folding.history,
            start,
            end,
            self.compacted_count,
            summary,
        )?;
        if let Some(fold) = self.folding.folds.iter_mut().find(|f| f.id == id) {
            fold.auto = true;
        }
        self.fold_changed("auto_fold");
        Ok(id)
    }

    pub fn persisted_state_matches(
        &self,
        state: Option<&crate::session::StoredCompactionState>,
    ) -> bool {
        match state {
            None => self.active_summary.is_none() && self.folding.folds.is_empty(),
            Some(state) => {
                self.compacted_count == state.compacted_count
                    && self.folding.folds == state.folds
                    && match &self.active_summary {
                        Some(summary) => {
                            summary.text == state.summary_text
                                && summary.openai_encrypted_content
                                    == state.openai_encrypted_content
                                && summary.covers_up_to_turn == state.covers_up_to_turn
                                && summary.original_turn_count == state.original_turn_count
                        }
                        None => {
                            state.summary_text.is_empty()
                                && state.openai_encrypted_content.is_none()
                                && state.compacted_count == 0
                        }
                    }
            }
        }
    }

    pub fn persisted_state(&self) -> Option<crate::session::StoredCompactionState> {
        if self.active_summary.is_none() && self.folding.folds.is_empty() {
            return None;
        }
        let summary = self.active_summary.as_ref();
        Some(crate::session::StoredCompactionState {
            summary_text: summary.map_or_else(String::new, |s| s.text.clone()),
            openai_encrypted_content: summary.and_then(|s| s.openai_encrypted_content.clone()),
            covers_up_to_turn: summary.map(|s| s.covers_up_to_turn).unwrap_or(0),
            original_turn_count: summary.map(|s| s.original_turn_count).unwrap_or(0),
            compacted_count: self.compacted_count,
            folds: self.folding.folds.clone(),
        })
    }

    pub fn messages_for_api_with(&mut self, all_messages: &[Message]) -> Vec<Message> {
        self.check_and_apply_compaction_with(all_messages);
        self.discard_oversized_openai_native_compaction();
        self.prepare_context_folds(all_messages);
        let mut result = Vec::new();
        if let Some(summary) = &self.active_summary {
            let block = summary
                .openai_encrypted_content
                .as_ref()
                .map(|text| ContentBlock::OpenAICompaction {
                    encrypted_content: text.to_string(),
                })
                .unwrap_or_else(|| ContentBlock::Text {
                    text: compacted_summary_text_block(&summary.text),
                    cache_control: None,
                });
            result.push(Message {
                role: Role::User,
                content: vec![block].into(),
                timestamp: None,
                tool_duration_ms: None,
            });
        }
        if self.mode == crate::config::CompactionMode::ModelDriven || !self.folding.folds.is_empty()
        {
            result.extend(self.folding.renderer.render(
                all_messages,
                &self.folding.folds,
                self.compacted_count,
                self.mode == crate::config::CompactionMode::ModelDriven,
            ));
        } else {
            result.extend(self.active_messages(all_messages).iter().cloned());
        }
        result
    }
}

/// Fold the ranges `plan` names, summarised by `provider`. Fail-open: any error
/// leaves the transcript untouched and is only logged. Returns the fold count.
pub async fn run_auto_fold(
    manager: &std::sync::Arc<tokio::sync::RwLock<CompactionManager>>,
    provider: Arc<dyn Provider>,
) -> usize {
    let plan = match manager.try_write() {
        Ok(mut manager) => manager.auto_fold_plan(),
        Err(_) => None,
    };
    let Some(plan) = plan else { return 0 };
    let mut folded = 0;
    for range in plan {
        let summary = match provider
            .complete_simple_with_usage(&range.prompt, folding::FOLD_SUMMARY_SYSTEM)
            .await
        {
            Ok((text, _usage)) => {
                match super::summary_generation::validate_compaction_summary(text) {
                    Ok(text) => text,
                    Err(error) => {
                        crate::logging::warn(&format!("[auto-fold] summary rejected: {error}"));
                        continue;
                    }
                }
            }
            Err(error) => {
                crate::logging::warn(&format!("[auto-fold] summary failed: {error}"));
                continue;
            }
        };
        let Ok(mut manager) = manager.try_write() else {
            continue;
        };
        match manager.apply_auto_fold(range.start, range.end, summary) {
            Ok(_) => folded += 1,
            Err(error) => crate::logging::warn(&format!("[auto-fold] fold rejected: {error}")),
        }
    }
    folded
}
