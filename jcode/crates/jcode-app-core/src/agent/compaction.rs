use super::*;
use jcode_compaction_core::folding::{FoldKind, message_ref};

impl Agent {
    pub(super) fn reseed_compaction_after_repair(&mut self) {
        let compaction = self.registry.compaction();
        let mode = match compaction.try_read() {
            Ok(manager) => Some(manager.mode()),
            Err(_) => None,
        };
        self.seed_compaction_from_session();
        if let (Some(mode), Ok(mut manager)) = (mode, compaction.try_write()) {
            manager.set_mode(mode);
        }
    }

    pub(super) fn release_unfolded_provider_cache(&mut self) {
        if !self.locked_tools_fold_mode {
            self.session.release_provider_messages_cache();
        }
    }

    pub(super) fn accept_native_compaction(&self, encrypted: Option<String>) -> Option<String> {
        if self.locked_tools_fold_mode {
            // Native artifacts cover the provider view, not canonical transcript ranges.
            None
        } else {
            encrypted
        }
    }

    pub(super) fn messages_for_provider(&mut self) -> (Vec<Message>, Option<CompactionEvent>) {
        let compaction = self.registry.compaction();
        if let Ok(mut manager) = compaction.try_write() {
            let folding = manager.mode() == crate::config::CompactionMode::ModelDriven;
            if folding || self.provider.supports_compaction() || self.session.compaction.is_some() {
                let discarded = manager.discard_oversized_openai_native_compaction();
                let all_messages = self.session.provider_messages();
                if folding {
                    manager.ensure_context_fits(all_messages, self.provider.clone());
                }
                let messages = manager.messages_for_api_with(all_messages);
                crate::compaction::live_session::publish(&self.session.id, &compaction);
                let event = manager.take_compaction_event();
                let compaction_usage = manager.take_compaction_usage();
                // A fold tool mutated this manager during the last turn; the
                // session only learns about folds through the agent, so write it
                // here (sync persists on its own when the states differ).
                let folded = crate::compaction::live_session::take_dirty(&self.session.id);
                if folded {
                    // A model-issued fold answers the outstanding nudge.
                    self.fold_nudge_outstanding = false;
                }
                if event.is_some() || discarded || folded {
                    self.sync_session_compaction_state_from_manager(&manager);
                }
                let usage_recorded = !compaction_usage.is_empty();
                self.session.compaction_usage.extend(compaction_usage);
                if event.is_some() {
                    self.note_compaction_applied();
                    self.persist_session_best_effort("compaction completion");
                } else if usage_recorded {
                    self.persist_session_best_effort("compaction usage");
                }
                return (messages, event);
            }
        }
        (self.session.provider_messages().to_vec(), None)
    }

    /// Fold the oldest ranges ourselves when the model ignored the nudge and the
    /// window is nearly full. Fail-open: errors leave the transcript as is.
    pub(super) async fn auto_fold_context(
        &mut self,
        tools: &[ToolDefinition],
        messages: &mut Vec<Message>,
    ) {
        if !tools.iter().any(|tool| tool.name == "fold") {
            return;
        }
        let compaction = self.registry.compaction();
        let folded = crate::compaction::run_auto_fold(&compaction, self.provider.clone()).await;
        if folded > 0 {
            crate::compaction::live_session::mark_dirty(&self.session.id);
            *messages = self.messages_for_provider().0;
            self.drop_foreign_replay_blocks(messages);
            self.note_compaction_applied();
        }
    }

    pub(super) fn append_context_fold_nudge(
        &mut self,
        tools: &[ToolDefinition],
        messages: &mut Vec<Message>,
    ) {
        if !tools.iter().any(|tool| tool.name == "fold") {
            return;
        }
        let compaction = self.registry.compaction();
        // A busy manager skips this advisory nudge. It is retried next turn.
        let nudge = match compaction.try_write() {
            Ok(mut manager) => manager.context_fold_nudge(),
            Err(_) => None,
        };
        if let Some(nudge) = nudge {
            // The model now has the offer; the sweep gate can force a fold
            // turn only after it declines (plan 7.2).
            self.fold_nudge_outstanding = true;
            let mut message = Message::user(&nudge);
            self.add_message_with_display_role(
                Role::User,
                message.content.clone(),
                Some(StoredDisplayRole::System),
            );
            message.timestamp = self
                .session
                .messages
                .last()
                .and_then(|stored| stored.timestamp);
            messages.push(message);
        }
    }

    pub(super) async fn refresh_fold_tool_snapshot(&mut self) {
        let enabled = self.compaction_mode().await == crate::config::CompactionMode::ModelDriven;
        if enabled != self.locked_tools_fold_mode {
            self.note_compaction_applied();
            self.mcp_late_register_resolved = false;
        }
        self.locked_tools_fold_mode = enabled;
    }

    /// Flush an idle session before optional process replacement. Never abandon
    /// a pending compaction or lose a completed summary that has not been polled.
    pub(crate) fn checkpoint_idle_runtime_upgrade(&mut self) -> Result<()> {
        self.poll_compaction_completion_event();
        let compaction = self.registry.compaction();
        let manager = compaction
            .try_read()
            .map_err(|_| anyhow::anyhow!("compaction state is busy"))?;
        anyhow::ensure!(!manager.is_compacting(), "compaction is still running");
        self.session.compaction = manager.persisted_state().map(Arc::new);
        // Prepared blank sessions also have externally visible IDs. Ordinary
        // save intentionally skips these until the first user message.
        self.session.save_prepared()?;
        let pending = self
            .soft_interrupt_queue
            .try_lock()
            .map_err(|_| anyhow::anyhow!("queued input is busy or poisoned"))?;
        crate::soft_interrupt_store::overwrite(self.session_id(), &pending)?;
        Ok(())
    }

    pub(super) fn note_compaction_applied(&mut self) {
        self.fold_nudge_outstanding = false;
        self.cache_tracker.reset();
        self.kv_cache_monitor.reset();
        self.locked_tools = None;
        self.provider_session_id = None;
        self.session.provider_session_id = None;
    }

    pub fn poll_compaction_completion_event(&mut self) -> Option<CompactionEvent> {
        let provider_messages = self.session.messages_for_provider();
        let compaction = self.registry.compaction();
        let event = match compaction.try_write() {
            Ok(mut manager) => {
                let event = manager.poll_compaction_event_with(&provider_messages);
                if event.is_some() {
                    self.sync_session_compaction_state_from_manager(&manager);
                }
                event
            }
            Err(_) => return None,
        };

        if event.is_some() {
            self.note_compaction_applied();
            self.persist_session_best_effort("compaction completion");
        }

        event
    }

    /// `/compact` on the server side (plan 7.1): every variant folds through
    /// the fold engine, ignores the automatic SweepGate, and answers why when
    /// nothing is legal.
    pub async fn compact_command(&mut self, args: &[String]) -> CompactOutcome {
        let compaction = self.registry.compaction();
        let messages = self.session.provider_messages().to_vec();
        let outcome = run_compact_command(
            &compaction,
            &self.provider,
            &messages,
            args,
            &self.session.id,
        )
        .await;
        if outcome.success {
            // The next request's prompt differs: drop cached provider state and
            // let the session sync folds on the next turn, exactly like `fold`.
            crate::compaction::live_session::mark_dirty(&self.session.id);
            self.note_compaction_applied();
            if let Ok(manager) = compaction.try_write() {
                self.sync_session_compaction_state_from_manager(&manager);
            }
        }
        outcome
    }

    /// `/autocompact` (plan 7.1): on/off/threshold over the SweepGate knobs.
    pub fn autocompact_command(&mut self, args: &[String]) -> CompactOutcome {
        let compaction = self.registry.compaction();
        run_autocompact_command(&compaction, args)
    }

    /// `/context` payload: the `recall(status)` shape plus the live snapshot
    /// fields (plan 7.1).
    pub fn context_command_report(&self, messages: &[Message]) -> serde_json::Value {
        let context_window = self.provider.context_window();
        let max_output_tokens = self.provider.max_output_tokens();
        let compaction = self.registry.compaction();
        let report = match compaction.try_read() {
            Ok(manager) => context_snapshot_report(
                &manager,
                messages,
                context_window,
                max_output_tokens,
            ),
            Err(_) => serde_json::json!({}),
        };
        report
    }
}

// ---------------------------------------------------------------------------
// Manual `/compact`, `/context`, `/autocompact` (plan 7.1)
// ---------------------------------------------------------------------------

/// Preview cap for candidate ranges in `/context` (same as `recall(status)`).
pub const CONTEXT_CANDIDATE_PREVIEW: usize = 20;
/// Model summaries one manual `/compact` may request before it stops.
const MAX_MANUAL_MODEL_FOLDS: usize = 4;
/// Ceiling on one fold prompt, in tokens, so a manual fold stays a bounded call.
const MANUAL_FOLD_PROMPT_TOKEN_CAP: usize = 60_000;

/// Parsed `/compact` arguments, shared by every transport.
#[derive(Debug, Clone, PartialEq)]
pub enum CompactArgs {
    /// `/compact`, `/compact <focus>`, `/compact --extractive`, `/compact consolidate`.
    Fold(ManualCompactRequest),
    /// `/compact unfold <fold>`, `/compact pin <fold>`, `/compact unpin <fold>`.
    FoldAction(FoldActionRequest),
    /// `/compact mode` or `/compact status`.
    ModeReport,
    /// `/compact mode <mode>`.
    SetMode(crate::config::CompactionMode),
}

/// Which mutation `/compact` applies to one existing fold.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FoldActionKind {
    /// Restore the folded span's originals to the model's context.
    Unfold,
    /// Pin the fold's span so folding leaves it alone.
    Pin,
    /// Drop the pin on the fold's span.
    Unpin,
}

impl FoldActionKind {
    pub fn as_str(self) -> &'static str {
        match self {
            FoldActionKind::Unfold => "unfold",
            FoldActionKind::Pin => "pin",
            FoldActionKind::Unpin => "unpin",
        }
    }
}

/// One `/compact unfold|pin|unpin <fold>` request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoldActionRequest {
    pub action: FoldActionKind,
    pub fold_id: u64,
}

/// One manual fold request (plan 7.1).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ManualCompactRequest {
    pub extractive: bool,
    pub consolidate: bool,
    pub focus: Option<String>,
}

/// Result of one `/compact` or `/autocompact` invocation.
#[derive(Debug, Clone)]
pub struct CompactOutcome {
    pub success: bool,
    pub data: serde_json::Value,
    pub message: String,
}

impl CompactOutcome {
    pub fn ok(data: serde_json::Value, message: impl Into<String>) -> Self {
        Self {
            success: true,
            data,
            message: message.into(),
        }
    }

    pub fn error(message: impl Into<String>) -> Self {
        let message = message.into();
        Self {
            success: false,
            data: serde_json::json!({ "ok": false, "error": message }),
            message,
        }
    }
}

/// Every condition the last-resort forced fold turn needs (plan 7.2): the config
/// gate is on, the window is not overflowing (hard overflow keeps the extractive
/// fallback immediate), the model declined the last nudge, this trigger has not
/// forced a turn yet, and the `fold` tool is exposed.
pub(crate) fn forced_fold_turn_allowed(
    force_fold_turn: bool,
    overflow: bool,
    nudge_outstanding: bool,
    already_forced_at_revision: bool,
    fold_tool_exposed: bool,
) -> bool {
    force_fold_turn
        && !overflow
        && nudge_outstanding
        && !already_forced_at_revision
        && fold_tool_exposed
}

/// Parse a fold reference (`f12`, `#12`, or a bare `12`) into its fold id.
fn parse_fold_ref(value: &str) -> Option<u64> {
    let trimmed = value.trim().trim_start_matches('#');
    let digits = trimmed
        .strip_prefix('f')
        .or_else(|| trimmed.strip_prefix('F'))
        .unwrap_or(trimmed);
    digits.parse::<u64>().ok().filter(|id| *id > 0)
}

/// Parse `/compact` arguments. `mode`/`status` only lead; flags and a focus
/// phrase may combine otherwise (except `--extractive` with a focus phrase).
pub fn parse_compact_args(args: &[String]) -> Result<CompactArgs, String> {
    let words: Vec<&str> = args
        .iter()
        .map(|arg| arg.trim())
        .filter(|arg| !arg.is_empty())
        .collect();

    if let Some(first) = words.first() {
        let lower = first.to_ascii_lowercase();
        let action = match lower.as_str() {
            "unfold" => Some(FoldActionKind::Unfold),
            "pin" => Some(FoldActionKind::Pin),
            "unpin" => Some(FoldActionKind::Unpin),
            _ => None,
        };
        if let Some(action) = action {
            if words.len() != 2 {
                return Err(format!("Usage: /compact {} <fold>", action.as_str()));
            }
            let Some(fold_id) = parse_fold_ref(words[1]) else {
                return Err(format!(
                    "Unknown fold '{}'. Pass a fold reference such as f12.",
                    words[1]
                ));
            };
            return Ok(CompactArgs::FoldAction(FoldActionRequest { action, fold_id }));
        }
        if lower == "status" {
            if words.len() > 1 {
                return Err("Usage: /compact status".to_string());
            }
            return Ok(CompactArgs::ModeReport);
        }
        if lower == "mode" {
            if words.len() == 1 {
                return Ok(CompactArgs::ModeReport);
            }
            if words.len() == 2 {
                let Some(mode) = crate::config::CompactionMode::parse(words[1]) else {
                    return Err(format!(
                        "Unknown compaction mode '{}'. Available: reactive, proactive, semantic, model_driven (alias: fold).",
                        words[1]
                    ));
                };
                return Ok(CompactArgs::SetMode(mode));
            }
            return Err(
                "Usage: /compact mode [reactive|proactive|semantic|model_driven|fold]".to_string(),
            );
        }
    }

    let mut request = ManualCompactRequest::default();
    let mut focus: Vec<&str> = Vec::new();
    for word in &words {
        let lower = word.to_ascii_lowercase();
        match lower.as_str() {
            "--extractive" | "-e" | "extractive" => request.extractive = true,
            "--consolidate" | "consolidate" => request.consolidate = true,
            _ if word.starts_with("--") => {
                return Err(format!(
                    "Unknown /compact flag '{word}'. Use --extractive, --consolidate, or a focus phrase."
                ));
            }
            _ => focus.push(word),
        }
    }
    if !focus.is_empty() {
        request.focus = Some(focus.join(" "));
    }
    if request.extractive && request.focus.is_some() {
        return Err(
            "--extractive folds mechanically; a focus phrase asks the model to write the summary. Use one or the other."
                .to_string(),
        );
    }
    Ok(CompactArgs::Fold(request))
}

/// One manual `/compact` invocation: folds, consolidates, reports or sets mode.
pub async fn run_compact_command(
    compaction: &Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>,
    provider: &Arc<dyn Provider>,
    messages: &[Message],
    args: &[String],
    session_id: &str,
) -> CompactOutcome {
    match parse_compact_args(args) {
        Err(error) => CompactOutcome::error(error),
        Ok(CompactArgs::ModeReport) => compact_mode_report(compaction),
        Ok(CompactArgs::SetMode(mode)) => compact_set_mode(compaction, mode),
        Ok(CompactArgs::FoldAction(action)) => run_fold_action(compaction, &action),
        Ok(CompactArgs::Fold(request)) => {
            if request.consolidate {
                run_manual_consolidate(compaction, provider, messages, &request, session_id).await
            } else {
                run_manual_fold(compaction, provider, messages, &request, session_id).await
            }
        }
    }
}

/// Apply `/compact unfold|pin|unpin <fold>` to one existing fold.
///
/// Synchronous engine mutation shared by the server runtime command and the
/// local TUI handler: the transcript fold row is the client entry point for
/// these actions.
pub fn run_fold_action(
    compaction: &Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>,
    request: &FoldActionRequest,
) -> CompactOutcome {
    let Ok(mut manager) = compaction.try_write() else {
        return CompactOutcome::error("Compaction engine is busy; try again.");
    };
    let Some(fold) = manager
        .folds()
        .iter()
        .find(|fold| fold.id == request.fold_id)
        .cloned()
    else {
        return CompactOutcome::error(format!(
            "No fold f{}. Use /context to list folds.",
            request.fold_id
        ));
    };
    let fold_ref = format!("f{}", fold.id);
    let range = ref_range(fold.start, fold.end);
    let result = match request.action {
        FoldActionKind::Unfold => manager.decompress_context(fold.id),
        FoldActionKind::Pin => manager.pin_range(fold.start, fold.end),
        FoldActionKind::Unpin => {
            if manager.unpin_range(fold.start, fold.end) {
                Ok(())
            } else {
                Err(format!("{fold_ref} ({range}) was not pinned."))
            }
        }
    };
    if let Err(error) = result {
        return CompactOutcome::error(error);
    }
    let message = match request.action {
        FoldActionKind::Unfold => {
            format!("Unfolded {fold_ref} ({range}): originals restored to context.")
        }
        FoldActionKind::Pin => {
            format!("Pinned {fold_ref} ({range}): folds will leave this span alone.")
        }
        FoldActionKind::Unpin => format!("Unpinned {fold_ref} ({range})."),
    };
    let pins: Vec<serde_json::Value> = manager
        .pins()
        .iter()
        .map(|&(start, end)| {
            serde_json::json!({
                "start": start,
                "end": end,
                "range": ref_range(start, end),
            })
        })
        .collect();
    CompactOutcome::ok(
        serde_json::json!({
            "ok": true,
            "action": request.action.as_str(),
            "fold": {
                "id": fold.id,
                "ref": fold_ref,
                "range": range,
                "start": fold.start,
                "end": fold.end,
            },
            "pins": pins,
            "active_folds": manager.folds().iter().filter(|fold| fold.active).count(),
        }),
        message,
    )
}

/// `/autocompact` (plan 7.1): on/off/threshold control over the SweepGate knobs.
pub fn run_autocompact_command(
    compaction: &Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>,
    args: &[String],
) -> CompactOutcome {
    let words: Vec<&str> = args
        .iter()
        .map(|arg| arg.trim())
        .filter(|arg| !arg.is_empty())
        .collect();

    let mut policy = crate::config::CompactionPolicy::default();
    let mut error: Option<String> = None;
    let mut changed = false;

    if words.is_empty() {
        // status
    } else {
        match words[0].to_ascii_lowercase().as_str() {
            "status" | "show" => {}
            "on" | "enable" => {
                policy.sweep_enabled = Some(true);
                changed = true;
            }
            "off" | "disable" => {
                policy.sweep_enabled = Some(false);
                changed = true;
            }
            "toggle" => {
                // Filled in below once the current value is known.
                changed = true;
                policy.sweep_enabled = Some(true);
            }
            "threshold" | "target" | "pressure" => {
                if words.len() != 2 {
                    error = Some("Usage: /autocompact threshold <0.1-0.95>".to_string());
                } else {
                    match parse_fraction(words[1]) {
                        Ok(value) if (0.05..=0.95).contains(&value) => {
                            policy.sweep_target_usage = Some(value);
                            changed = true;
                        }
                        Ok(_) => {
                            error = Some(
                                "Sweep threshold must be between 0.05 and 0.95 (a fraction of the usable window)."
                                    .to_string(),
                            );
                        }
                        Err(error_text) => error = Some(error_text),
                    }
                }
            }
            "cut" | "min-cut" => {
                if words.len() != 2 {
                    error = Some("Usage: /autocompact cut <0.05-0.9>".to_string());
                } else {
                    match parse_fraction(words[1]) {
                        Ok(value) if (0.05..=0.90).contains(&value) => {
                            policy.sweep_min_cut_fraction = Some(value);
                            changed = true;
                        }
                        Ok(_) => {
                            error = Some(
                                "Minimum cut must be between 0.05 and 0.90 (fraction of the projected prompt)."
                                    .to_string(),
                            );
                        }
                        Err(error_text) => error = Some(error_text),
                    }
                }
            }
            "calls" | "cooldown" => {
                if words.len() != 2 {
                    error = Some("Usage: /autocompact calls <n>".to_string());
                } else {
                    match words[1].parse::<usize>() {
                        Ok(value) if (1..=64).contains(&value) => {
                            policy.sweep_max_calls_between = Some(value);
                            changed = true;
                        }
                        _ => {
                            error = Some(
                                "Calls between sweeps must be a whole number from 1 to 64."
                                    .to_string(),
                            );
                        }
                    }
                }
            }
            "soft" | "soft-limit" => {
                match parse_token_ceiling(&words) {
                    Ok(value) => {
                        policy.sweep_soft_limit_tokens = Some(value);
                        changed = true;
                    }
                    Err(error_text) => error = Some(error_text),
                }
            }
            "hard" | "hard-limit" => match parse_token_ceiling(&words) {
                Ok(value) => {
                    policy.sweep_hard_limit_tokens = Some(value);
                    changed = true;
                }
                Err(error_text) => error = Some(error_text),
            },
            "consolidate" | "consolidation" => match parse_token_ceiling(&words) {
                Ok(value) => {
                    policy.sweep_consolidate_summary_tokens = Some(value);
                    changed = true;
                }
                Err(error_text) => error = Some(error_text),
            },
            other => {
                error = Some(format!(
                    "Unknown /autocompact option '{other}'. Usage: /autocompact [on|off|status|threshold <fraction>|cut <fraction>|calls <n>|soft <tokens>|hard <tokens>|consolidate <tokens>]"
                ));
            }
        }
    }

    if let Some(error) = error {
        return CompactOutcome::error(error);
    }

    let is_toggle = words
        .first()
        .map(|word| word.eq_ignore_ascii_case("toggle"))
        .unwrap_or(false);

    match compaction.try_write() {
        Ok(mut manager) => {
            if is_toggle {
                let current = manager.compaction_config().sweep_enabled;
                policy.sweep_enabled = Some(!current);
            }
            if !policy.is_empty() {
                manager.apply_policy(&policy);
            }
            let data = compaction_policy_report(&manager);
            let summary = policy_summary_text(manager.compaction_config());
            let message = if changed || is_toggle {
                format!("✓ autocompact updated\n{summary}")
            } else {
                summary
            };
            CompactOutcome::ok(data, message)
        }
        Err(_) => CompactOutcome::error("Compaction state is busy. Retry /autocompact in a moment."),
    }
}

fn parse_token_ceiling(words: &[&str]) -> Result<usize, String> {
    if words.len() != 2 {
        return Err(format!("Usage: /autocompact {} <tokens>", words[0]));
    }
    let raw = words[1].trim();
    let parsed = raw
        .parse::<usize>()
        .map_err(|_| format!("'{}' is not a whole number of tokens. Use 0 to turn the ceiling off.", raw))?;
    if parsed > 10_000_000 {
        return Err(format!(
            "Token ceilings must be at most 10000000; got {parsed}."
        ));
    }
    Ok(parsed)
}

fn parse_fraction(word: &str) -> Result<f32, String> {
    let trimmed = word.trim().trim_end_matches('%');
    let value: f32 = trimmed
        .parse()
        .map_err(|_| format!("'{word}' is not a number. Use a fraction like 0.6 or a percent like 60%."))?;
    if !value.is_finite() {
        return Err(format!("'{word}' is not a finite number."));
    }
    if word.trim().ends_with('%') || value > 1.0 {
        Ok(value / 100.0)
    } else {
        Ok(value)
    }
}

/// Live `[compaction]` knobs the gate reads, reported by `/compact status`,
/// `/autocompact` and `/context`.
pub fn compaction_policy_report(
    manager: &crate::compaction::CompactionManager,
) -> serde_json::Value {
    let cfg = manager.compaction_config();
    serde_json::json!({
        "command": "compact",
        "mode": manager.mode().as_str(),
        "standard_compaction": manager.standard_compaction_enabled(),
        "sweep_enabled": cfg.sweep_enabled,
        "sweep_target_usage": cfg.sweep_target_usage,
        "sweep_min_cut_fraction": cfg.sweep_min_cut_fraction,
        "sweep_max_calls_between": cfg.sweep_max_calls_between,
        "sweep_soft_limit_tokens": cfg.sweep_soft_limit_tokens,
        "sweep_hard_limit_tokens": cfg.sweep_hard_limit_tokens,
        "sweep_consolidate_summary_tokens": cfg.sweep_consolidate_summary_tokens,
        "fold_keep_recent": cfg.fold_keep_recent,
        "fold_keep_candidate_recent": cfg.fold_keep_candidate_recent,
        "fold_keep_tail_tokens": cfg.fold_keep_tail_tokens,
        "auto_fold": cfg.auto_fold,
        "auto_fold_pressure": cfg.auto_fold_pressure,
        "aux_summarizer_model": cfg.aux_summarizer_model,
    })
}

/// Human-readable sweep policy summary shared by `/autocompact` and `/compact status`.
pub fn policy_summary_text(cfg: &crate::config::CompactionConfig) -> String {
    let ceiling = |tokens: usize| {
        if tokens == 0 {
            "off".to_string()
        } else {
            format!("{tokens} tokens")
        }
    };
    format!(
        "autocompact: {}\n\
        sweep target: {:.0}% of the usable window\n\
        minimum cut: {:.0}% of the projected prompt\n\
        calls between sweeps: {}\n\
        soft ceiling: {}\n\
        hard ceiling: {}\n\
        consolidate summaries at: {}\n\
        retention: {} verbatim messages, {} candidate window, {} tail tokens\n\
        summarizer: {}",
        if cfg.sweep_enabled { "on" } else { "off" },
        cfg.sweep_target_usage * 100.0,
        cfg.sweep_min_cut_fraction * 100.0,
        cfg.sweep_max_calls_between,
        ceiling(cfg.sweep_soft_limit_tokens),
        ceiling(cfg.sweep_hard_limit_tokens),
        ceiling(cfg.sweep_consolidate_summary_tokens),
        cfg.fold_keep_recent,
        cfg.fold_keep_candidate_recent,
        cfg.fold_keep_tail_tokens,
        cfg.aux_summarizer_model
            .as_deref()
            .map(str::trim)
            .filter(|model| !model.is_empty())
            .unwrap_or("session model"),
    )
}

/// Candidate ranges `/compact` may fold: oldest first, never inside the
/// retention tail or a pending tool pair, never pinned, never an unfold hold.
fn legal_manual_candidates(
    manager: &crate::compaction::CompactionManager,
) -> Vec<jcode_compaction_core::folding::FoldCandidate> {
    let history = manager.history();
    let pending_pair = crate::compaction::pending_pair_messages(history);
    let protected_start = history.len().saturating_sub(pending_pair);
    let overlaps = |a: (usize, usize), b: (usize, usize)| a.0 <= b.1 && b.0 <= a.1;
    let pins = manager.pins();
    let folds = manager.folds();
    manager
        .current_candidates(usize::MAX)
        .into_iter()
        .filter(|candidate| candidate.end < protected_start)
        .filter(|candidate| {
            !pins
                .iter()
                .any(|pin| overlaps((candidate.start, candidate.end), *pin))
        })
        .filter(|candidate| {
            !folds.iter().any(|fold| {
                fold.decompressed_at.is_some()
                    && !fold.active
                    && fold.superseded_by.is_none()
                    && overlaps((candidate.start, candidate.end), (fold.start, fold.end))
            })
        })
        .collect()
}

/// Why `/compact` found nothing to do, naming the actual blocker (plan 5.1).
fn manual_nothing_reason(manager: &crate::compaction::CompactionManager) -> String {
    let history = manager.history();
    let pending_pair = crate::compaction::pending_pair_messages(history);
    let protected_start = history.len().saturating_sub(pending_pair);
    let all = manager.current_candidates(usize::MAX);
    if !all.is_empty() && all.iter().all(|candidate| candidate.end >= protected_start) {
        return "Nothing foldable: the only candidate ranges end in a pending tool call/result pair. Finish the turn first.".to_string();
    }
    manager.nothing_foldable_reason()
}

/// `/compact` fold path: fold the oldest legal candidates until the projected
/// prompt reaches the sweep target (or nothing legal remains).
async fn run_manual_fold(
    compaction: &Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>,
    provider: &Arc<dyn Provider>,
    messages: &[Message],
    request: &ManualCompactRequest,
    session_id: &str,
) -> CompactOutcome {
    let mode = match compaction.try_read() {
        Ok(manager) => manager.mode(),
        Err(_) => return CompactOutcome::error("Compaction state is busy. Retry /compact in a moment."),
    };
    if mode != crate::config::CompactionMode::ModelDriven {
        return CompactOutcome::error(format!(
            "Compaction mode is '{}'. Manual /compact folds ranges with the fold engine: run `/compact mode model_driven` first.",
            mode.as_str()
        ));
    }

    let context_window = provider.context_window();
    let max_output_tokens = provider.max_output_tokens();
    let mut folded: Vec<serde_json::Value> = Vec::new();
    let mut notes: Vec<String> = Vec::new();
    let mut blocked_reason: Option<String> = None;
    let mut failure: Option<String> = None;
    let mut model_calls = 0usize;
    let mut target_tokens = 0usize;
    let mut usable_window = 0usize;

    loop {
        if folded.len() >= crate::compaction::MAX_SWEEP_RANGES {
            break;
        }

        // Choose the next legal range under the lock.
        let step = {
            let mut manager = match compaction.try_write() {
                Ok(manager) => manager,
                Err(_) => {
                    failure.get_or_insert_with(|| {
                        "Compaction state is busy. Retry /compact in a moment.".to_string()
                    });
                    break;
                }
            };
            manager.prepare_context_folds(messages);
            usable_window = jcode_provider_core::usable_window(
                manager.token_budget(),
                context_window,
                max_output_tokens,
            );
            target_tokens = (usable_window as f32
                * manager.compaction_config().sweep_target_usage)
                .round() as usize;
            let projected = manager.context_snapshot_with(messages).effective_tokens() as usize;
            if !folded.is_empty() && projected <= target_tokens {
                break;
            }
            let Some(candidate) = legal_manual_candidates(&manager).into_iter().next() else {
                if folded.is_empty() {
                    blocked_reason = Some(manual_nothing_reason(&manager));
                }
                break;
            };

            // Kind rule (plan 4.3): tool-only ranges default to extractive,
            // prose defaults to the model, a focus phrase always asks the model.
            let kind = if request.extractive {
                FoldKind::Extractive
            } else if request.focus.is_some() {
                FoldKind::Model
            } else if candidate.text_chars == 0 {
                FoldKind::Extractive
            } else {
                FoldKind::Model
            };
            if kind == FoldKind::Model && model_calls >= MAX_MANUAL_MODEL_FOLDS {
                notes.push(format!(
                    "Stopped after {MAX_MANUAL_MODEL_FOLDS} model summaries; run /compact again to continue."
                ));
                break;
            }

            let start_ref = message_ref(candidate.start);
            let end_ref = message_ref(candidate.end);
            let visible_chars = manager
                .fold_preview(&start_ref, &end_ref)
                .map(|(_, chars)| chars)
                .unwrap_or(0);
            let range: Vec<Message> = manager
                .history()
                .get(candidate.start..=candidate.end)
                .map(|slice| slice.to_vec())
                .unwrap_or_default();
            let prompt_chars = fold_prompt_chars(&manager, usable_window);
            (
                candidate,
                kind,
                start_ref,
                end_ref,
                visible_chars,
                range,
                prompt_chars,
            )
        };

        let (candidate, requested_kind, start_ref, end_ref, visible_chars, range, prompt_chars) =
            step;
        let mut kind = requested_kind;
        let mut summary = String::new();

        if kind == FoldKind::Model {
            match summarize_range(
                provider,
                &range,
                candidate.start,
                prompt_chars,
                request.focus.as_deref(),
            )
            .await
            {
                Ok(text) => {
                    match jcode_compaction_core::fold_summary::validate_summary(&text, visible_chars)
                    {
                        Ok(()) => {
                            summary = text;
                            model_calls += 1;
                        }
                        Err(error) => {
                            notes.push(format!(
                                "Model summary for {start_ref}..{end_ref} rejected ({error}); folded it extractively instead."
                            ));
                            kind = FoldKind::Extractive;
                        }
                    }
                }
                Err(error) => {
                    notes.push(format!(
                        "Summarizer unavailable for {start_ref}..{end_ref} ({error}); folded it extractively instead."
                    ));
                    kind = FoldKind::Extractive;
                }
            }
        }

        let applied = {
            let mut manager = match compaction.try_write() {
                Ok(manager) => manager,
                Err(_) => {
                    failure.get_or_insert_with(|| {
                        "Compaction state is busy. Retry /compact in a moment.".to_string()
                    });
                    break;
                }
            };
            match manager.compress_context_with(&start_ref, &end_ref, kind, summary, false) {
                Ok(id) => {
                    let summary_chars = manager
                        .folds()
                        .iter()
                        .find(|fold| fold.id == id)
                        .map(|fold| fold.summary.chars().count())
                        .unwrap_or(0);
                    folded.push(serde_json::json!({
                        "id": id,
                        "ref": format!("f{id}"),
                        "range": format!("{start_ref}..{end_ref}"),
                        "start": candidate.start,
                        "end": candidate.end,
                        "messages": candidate.msgs(),
                        "tokens": candidate.tokens,
                        "kind": kind.as_str(),
                        "chars_in": visible_chars,
                        "summary_chars": summary_chars,
                    }));
                    true
                }
                Err(error) => {
                    failure = Some(error);
                    false
                }
            }
        };
        if !applied {
            break;
        }
    }

    let after = match compaction.try_read() {
        Ok(manager) => {
            let snapshot = manager.context_snapshot_with(messages);
            let boundary = manager.fold_boundary();
            serde_json::json!({
                "observed": snapshot.observed_tokens,
                "estimated": snapshot.estimated_tokens,
                "effective": snapshot.effective_tokens(),
                "limit": snapshot.limit,
                "source": snapshot.source.as_str(),
                "folds": snapshot.active_folds,
                "saved_chars": snapshot.folded_chars_saved,
                "summary_chars": snapshot.summary_chars,
                "compacted_count": snapshot.compacted_count,
                "usable_window": usable_window,
                "target_tokens": target_tokens,
                "keep_messages": boundary.0,
                "first_foldable": boundary.1,
                "message_count": boundary.2,
            })
        }
        Err(_) => serde_json::json!({ "usable_window": usable_window, "target_tokens": target_tokens }),
    };

    let success = failure.is_none() && !folded.is_empty();
    let data = serde_json::json!({
        "command": "compact",
        "session_id": session_id,
        "ok": success,
        "folded": folded,
        "fold_count": folded.len(),
        "notes": notes,
        "reason": blocked_reason,
        "error": failure,
        "context": after,
    });

    let mut lines: Vec<String> = Vec::new();
    if !folded.is_empty() {
        let header = if folded.len() == 1 {
            "Folded 1 range".to_string()
        } else {
            format!("Folded {} ranges", folded.len())
        };
        lines.push(format!(
            "✓ {header} (manual fold, sweep gate bypassed):"
        ));
        for entry in &folded {
            let id = entry["id"].as_u64().unwrap_or_default();
            let range = entry["range"].as_str().unwrap_or_default();
            let kind = entry["kind"].as_str().unwrap_or_default();
            let tokens = entry["tokens"].as_u64().unwrap_or_default() as usize;
            let chars_in = entry["chars_in"].as_u64().unwrap_or_default();
            let summary_chars = entry["summary_chars"].as_u64().unwrap_or_default();
            lines.push(format!(
                "  f{id} {range} · {kind} · {} → {summary_chars} chars (from {chars_in})",
                jcode_compaction_core::folding::format_tokens(tokens)
            ));
        }
        let before_tokens = after["estimated"].as_u64().unwrap_or_default();
        let effective = after["effective"].as_u64().unwrap_or_default();
        if usable_window > 0 {
            lines.push(format!(
                "Context now {} effective / {} estimated of {} usable window (target {})",
                jcode_compaction_core::folding::format_tokens(effective as usize),
                jcode_compaction_core::folding::format_tokens(before_tokens as usize),
                jcode_compaction_core::folding::format_tokens(usable_window),
                jcode_compaction_core::folding::format_tokens(target_tokens),
            ));
        }
    }
    for note in &notes {
        lines.push(format!("• {note}"));
    }
    if let Some(reason) = &blocked_reason {
        lines.push(reason.clone());
    }
    if let Some(error) = &failure {
        lines.push(format!("⚠ Cannot compact: {error}"));
    }
    if lines.is_empty() {
        lines.push("Nothing folded.".to_string());
    }

    let message = lines.join("\n");
    if success {
        CompactOutcome::ok(data, message)
    } else {
        CompactOutcome {
            success: false,
            data,
            message,
        }
    }
}

/// `/compact consolidate` (plan 6.2): supersede the oldest contiguous group of
/// active folds with one summary that cuts at least 30% of the visible range.
async fn run_manual_consolidate(
    compaction: &Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>,
    provider: &Arc<dyn Provider>,
    messages: &[Message],
    request: &ManualCompactRequest,
    session_id: &str,
) -> CompactOutcome {
    let step = {
        let mut manager = match compaction.try_write() {
            Ok(manager) => manager,
            Err(_) => {
                return CompactOutcome::error("Compaction state is busy. Retry /compact in a moment.")
            }
        };
        let mode = manager.mode();
        if mode != crate::config::CompactionMode::ModelDriven {
            return CompactOutcome::error(format!(
                "Compaction mode is '{}'. Consolidation supersedes folds in the fold engine: run `/compact mode model_driven` first.",
                mode.as_str()
            ));
        }
        manager.prepare_context_folds(messages);

        let mut active: Vec<jcode_compaction_core::folding::ContextFold> = manager
            .folds()
            .iter()
            .filter(|fold| fold.active)
            .cloned()
            .collect();
        active.sort_by_key(|fold| (fold.start, fold.id));
        let Some(first) = active.first().cloned() else {
            return CompactOutcome::error(
                "Nothing to consolidate: there are no active folds yet. Fold some messages with /compact first.",
            );
        };
        let mut group = vec![first];
        let mut end = group[0].end;
        for fold in active.iter().skip(1) {
            if fold.start <= end.saturating_add(1) {
                end = end.max(fold.end);
                group.push(fold.clone());
            } else {
                break;
            }
        }
        if group.len() < 2 {
            return CompactOutcome::error(format!(
                "Nothing to consolidate: only one active fold (f{} over {}..{}) is available. Folds merge once two active folds sit next to each other.",
                group[0].id,
                message_ref(group[0].start),
                message_ref(group[0].end),
            ));
        }

        let start_ref = message_ref(group[0].start);
        let end_ref = message_ref(end);
        let visible_chars = manager
            .fold_preview(&start_ref, &end_ref)
            .map(|(_, chars)| chars)
            .unwrap_or(0);
        let usable_window = jcode_provider_core::usable_window(
            manager.token_budget(),
            provider.context_window(),
            provider.max_output_tokens(),
        );
        let prompt_chars = fold_prompt_chars(&manager, usable_window);
        let folds_chars: usize = group.iter().map(|fold| fold.summary.chars().count()).sum();
        (group, start_ref, end_ref, visible_chars, folds_chars, prompt_chars)
    };

    let (group, start_ref, end_ref, visible_chars, folds_chars, prompt_chars) = step;
    let mut kind = if request.extractive {
        FoldKind::Extractive
    } else {
        FoldKind::Model
    };
    let mut summary = String::new();
    let mut notes: Vec<String> = Vec::new();

    if kind == FoldKind::Model {
        match summarize_consolidation(
            provider,
            &group,
            prompt_chars,
            request.focus.as_deref(),
        )
        .await
        {
            Ok(text) => match jcode_compaction_core::fold_summary::validate_summary(&text, visible_chars)
            {
                Ok(()) => summary = text,
                Err(error) => {
                    notes.push(format!(
                        "Model consolidation rejected ({error}); merged extractively instead."
                    ));
                    kind = FoldKind::Extractive;
                }
            },
            Err(error) => {
                notes.push(format!(
                    "Summarizer unavailable ({error}); merged extractively instead."
                ));
                kind = FoldKind::Extractive;
            }
        }
    }

    let result = {
        let mut manager = match compaction.try_write() {
            Ok(manager) => manager,
            Err(_) => {
                return CompactOutcome::error("Compaction state is busy. Retry /compact in a moment.")
            }
        };
        manager.supersede_folds(&start_ref, &end_ref, kind, summary)
    };

    let (data, message, success) = match result {
        Ok(id) => {
            let summary_chars = compaction
                .try_read()
                .ok()
                .and_then(|manager| {
                    manager
                        .folds()
                        .iter()
                        .find(|fold| fold.id == id)
                        .map(|fold| fold.summary.chars().count())
                })
                .unwrap_or(0);
            let merged: Vec<u64> = group.iter().map(|fold| fold.id).collect();
            let mut lines = vec![format!(
                "✓ Consolidated {} folds ({}) into f{id} over {start_ref}..{end_ref}",
                group.len(),
                merged
                    .iter()
                    .map(|id| format!("f{id}"))
                    .collect::<Vec<_>>()
                    .join(", ")
            )];
            lines.push(format!(
                "  {kind} summary · {summary_chars} chars from {folds_chars} chars of fold summaries ({visible_chars} visible chars in range)",
                kind = kind.as_str()
            ));
            lines.extend(notes.iter().map(|note| format!("• {note}")));
            let data = serde_json::json!({
                "command": "compact",
                "session_id": session_id,
                "ok": true,
                "consolidated": {
                    "id": id,
                    "ref": format!("f{id}"),
                    "range": format!("{start_ref}..{end_ref}"),
                    "kind": kind.as_str(),
                    "replaces": merged,
                    "chars_in": visible_chars,
                    "summary_chars": summary_chars,
                },
                "notes": notes,
            });
            (data, lines.join("\n"), true)
        }
        Err(error) => {
            let mut lines = vec![format!("⚠ Cannot consolidate: {error}")];
            lines.extend(notes.iter().map(|note| format!("• {note}")));
            let data = serde_json::json!({
                "command": "compact",
                "session_id": session_id,
                "ok": false,
                "error": error,
                "notes": notes,
            });
            (data, lines.join("\n"), false)
        }
    };

    if success {
        CompactOutcome::ok(data, message)
    } else {
        CompactOutcome {
            success: false,
            data,
            message,
        }
    }
}

/// Prompt budget for one fold summary call, in characters.
pub(super) fn fold_prompt_chars(
    manager: &crate::compaction::CompactionManager,
    usable_window: usize,
) -> usize {
    let window = usable_window.max(8_000);
    let summary_tokens = manager.compaction_config().fold_summary_token_limit(window);
    let prompt_tokens = window
        .saturating_sub(summary_tokens)
        .clamp(2_000, MANUAL_FOLD_PROMPT_TOKEN_CAP);
    prompt_tokens * crate::compaction::CHARS_PER_TOKEN
}

async fn summarize_range(
    provider: &Arc<dyn Provider>,
    range: &[Message],
    start_index: usize,
    prompt_chars: usize,
    focus: Option<&str>,
) -> Result<String, String> {
    let focus = focus.map(str::trim).filter(|focus| !focus.is_empty());
    let budget = prompt_chars.saturating_sub(
        focus.map(|focus| focus.len() + 96).unwrap_or(0),
    );
    // Same renderer the fold tool and auto-fold use: 8 KiB tool-result
    // excerpts with exit codes, error lines and reasoning instead of a
    // 500-byte tool-result truncation.
    let mut prompt = jcode_compaction_core::fold_summary::build_fold_summary_prompt_at(
        range,
        None,
        start_index,
        budget.max(1_000),
    );
    if let Some(focus) = focus {
        prompt.push_str(&format!("\n\nFocus this summary on: {focus}"));
    }
    let (text, _usage) = provider
        .complete_simple_with_usage(
            &prompt,
            jcode_compaction_core::fold_summary::FOLD_SUMMARY_SYSTEM,
        )
        .await
        .map_err(|error| error.to_string())?;
    Ok(text)
}

pub(super) async fn summarize_consolidation(
    provider: &Arc<dyn Provider>,
    group: &[jcode_compaction_core::folding::ContextFold],
    prompt_chars: usize,
    focus: Option<&str>,
) -> Result<String, String> {
    crate::compaction::summarize_consolidation(provider, group, prompt_chars, focus).await
}

/// `/context` payload: the `recall(status)` JSON shape (plan 7.1) plus the
/// live snapshot fields the 1.6 ContextState carries.
pub fn context_snapshot_report(
    manager: &crate::compaction::CompactionManager,
    messages: &[Message],
    context_window: usize,
    max_output_tokens: u32,
) -> serde_json::Value {
    let snapshot = manager.context_snapshot_with(messages);
    let len = messages.len();
    let history_len = manager.history().len();
    let usable = jcode_provider_core::usable_window(
        manager.token_budget(),
        context_window,
        max_output_tokens,
    );

    let context = serde_json::json!({
        "observed": snapshot.observed_tokens,
        "estimated": snapshot.estimated_tokens,
        "effective": snapshot.effective_tokens(),
        "limit": snapshot.limit,
        "source": snapshot.source.as_str(),
        "revision": snapshot.revision,
        "calibration": snapshot.calibration,
        "folds": snapshot.active_folds,
        "saved_chars": snapshot.folded_chars_saved,
        "summary_chars": snapshot.summary_chars,
        "compacted_count": snapshot.compacted_count,
        "context_window": context_window,
        "usable_window": usable,
        "token_budget": manager.token_budget(),
        "buckets": {
            "system": snapshot.buckets.system,
            "tools": snapshot.buckets.tools,
            "user": snapshot.buckets.user,
            "assistant": snapshot.buckets.assistant,
            "tool_result": snapshot.buckets.tool_result,
            "image": snapshot.buckets.image,
            "reasoning": snapshot.buckets.reasoning,
            "summaries": snapshot.buckets.summaries,
        },
    });

    let folds = manager.folds();
    let pins: Vec<serde_json::Value> = manager
        .pins()
        .iter()
        .map(|&(start, end)| {
            serde_json::json!({
                "start": start,
                "end": end,
                "range": ref_range(start, end),
            })
        })
        .collect();
    let fold_values: Vec<serde_json::Value> = folds
        .iter()
        .map(|fold| {
            let children: Vec<u64> = folds
                .iter()
                .filter(|other| other.superseded_by == Some(fold.id))
                .map(|other| other.id)
                .collect();
            let chars = fold.summary.chars().count();
            serde_json::json!({
                "id": fold.id,
                "ref": format!("f{}", fold.id),
                "range": ref_range(fold.start, fold.end.min(len.saturating_sub(1))),
                "start": fold.start,
                "end": fold.end,
                "active": fold.active,
                "auto": fold.auto,
                "kind": fold.kind.as_str(),
                "parent": fold.superseded_by,
                "children": children,
                "summary_chars": chars,
                "summary_tokens": chars / crate::compaction::CHARS_PER_TOKEN,
            })
        })
        .collect();

    let candidates: Vec<serde_json::Value> = manager
        .current_candidates(CONTEXT_CANDIDATE_PREVIEW)
        .iter()
        .map(|candidate| {
            serde_json::json!({
                "start": candidate.start,
                "end": candidate.end,
                "range": ref_range(candidate.start, candidate.end),
                "msgs": candidate.msgs(),
                "tokens": candidate.tokens,
                "tool_percent": candidate.tool_percent(),
            })
        })
        .collect();

    let (keep_messages, first_foldable, boundary_len) = manager.fold_boundary();
    let turns = messages.iter().filter(|m| m.role == Role::User).count();
    let last_fold = folds.iter().map(|fold| fold.id).max();

    serde_json::json!({
        "context": context,
        "pins": pins,
        "folds": fold_values,
        "candidates": candidates,
        "boundary": {
            "keep_messages": keep_messages,
            "keep_tail_tokens": manager.fold_keep_tail_tokens(),
            "compacted_count": manager.compacted_count(),
            "first_foldable": first_foldable,
            "first_foldable_ref": message_ref(first_foldable),
            "message_count": boundary_len,
            "history_len": history_len,
        },
        "session": {
            "turns": turns,
            "messages": len,
        },
        "last_fold": last_fold,
    })
}

/// `"m00040..m00092"` for an inclusive range, matching `recall(status)`.
fn ref_range(start: usize, end: usize) -> String {
    format!("{}..{}", message_ref(start), message_ref(end.max(start)))
}

/// Sync `/compact mode` / `/compact status` report shared by the server runtime
/// command and the local TUI handler.
pub fn compact_mode_report(
    compaction: &Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>,
) -> CompactOutcome {
    match compaction.try_read() {
        Ok(manager) => {
            let data = compaction_policy_report(&manager);
            let message = format!(
                "Compaction mode: {} (fold engine)\n{}",
                manager.mode().as_str(),
                policy_summary_text(manager.compaction_config()),
            );
            CompactOutcome::ok(data, message)
        }
        Err(_) => CompactOutcome::error("Compaction state is busy. Retry /compact in a moment."),
    }
}

/// Sync `/compact mode <mode>` path shared by the server runtime command and the
/// local TUI handler.
pub fn compact_set_mode(
    compaction: &Arc<tokio::sync::RwLock<crate::compaction::CompactionManager>>,
    mode: crate::config::CompactionMode,
) -> CompactOutcome {
    match compaction.try_write() {
        Ok(mut manager) => {
            manager.set_mode(mode.clone());
            let data = compaction_policy_report(&manager);
            CompactOutcome::ok(
                data,
                format!(
                    "✓ Compaction mode → {}\n{}",
                    mode.as_str(),
                    policy_summary_text(manager.compaction_config())
                ),
            )
        }
        Err(_) => CompactOutcome::error("Compaction state is busy. Retry /compact in a moment."),
    }
}

/// Render the `/context` payload (plan 7.1 / 1.6) as readable text.
///
/// The payload is built once (server runtime command, or the local TUI from the
/// same `context_snapshot_report`) and rendered here so the TUI never recomputes
/// engine numbers of its own.
pub fn render_context_report(data: &serde_json::Value) -> String {
    let context = &data["context"];
    let u64_of = |value: &serde_json::Value, key: &str| value[key].as_u64();

    let mut out = String::new();
    let source = context["source"].as_str().unwrap_or("estimated");
    let calibration = context["calibration"].as_f64().unwrap_or(1.0);
    out.push_str(&format!(
        "Context Accounting (source: {}, calibration {:.2})\n",
        source, calibration
    ));
    let effective = u64_of(context, "effective").unwrap_or(0);
    let observed = u64_of(context, "observed");
    let estimated = u64_of(context, "estimated").unwrap_or(0);
    let observed_text = match observed {
        Some(value) => format!("{} tokens", value),
        None => "n/a".to_string(),
    };
    out.push_str(&format!(
        "  effective      {} tokens (observed {}, estimated {})\n",
        effective, observed_text, estimated
    ));
    let limit = u64_of(context, "limit").unwrap_or(0);
    let window = u64_of(context, "context_window").unwrap_or(0);
    let usable = u64_of(context, "usable_window").unwrap_or(0);
    let budget = u64_of(context, "token_budget").unwrap_or(0);
    out.push_str(&format!(
        "  usable window  {} tokens (limit {}, model budget {}, context window {})\n",
        usable, limit, budget, window
    ));
    out.push_str(&format!(
        "  folds          {} active · {} chars saved · summary {} chars · compacted {}\n",
        u64_of(context, "folds").unwrap_or(0),
        u64_of(context, "saved_chars").unwrap_or(0),
        u64_of(context, "summary_chars").unwrap_or(0),
        u64_of(context, "compacted_count").unwrap_or(0),
    ));
    let buckets = &context["buckets"];
    if buckets.is_object() {
        let parts: Vec<String> = [
            "system",
            "tools",
            "user",
            "assistant",
            "tool_result",
            "image",
            "reasoning",
            "summaries",
        ]
        .iter()
        .map(|name| format!("{} {}", name, u64_of(buckets, name).unwrap_or(0)))
        .collect();
        out.push_str(&format!("  buckets        {}\n", parts.join(" · ")));
    }

    if let Some(boundary) = data["boundary"].as_object() {
        out.push_str(&format!(
            "\nBoundary\n  keep {} recent messages · tail {} tokens · foldable from {} ({} messages in history)\n",
            boundary
                .get("keep_messages")
                .and_then(|v| v.as_u64())
                .unwrap_or(0),
            boundary
                .get("keep_tail_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0),
            boundary
                .get("first_foldable_ref")
                .and_then(|v| v.as_str())
                .unwrap_or("?"),
            boundary
                .get("history_len")
                .and_then(|v| v.as_u64())
                .unwrap_or(0),
        ));
    }

    if let Some(pins) = data["pins"].as_array()
        && !pins.is_empty()
    {
        out.push_str(&format!("\nPins ({})\n", pins.len()));
        for pin in pins {
            out.push_str(&format!(
                "  {}\n",
                pin["range"].as_str().unwrap_or("?")
            ));
        }
    }

    if let Some(folds) = data["folds"].as_array() {
        let active = folds
            .iter()
            .filter(|fold| fold["active"].as_bool().unwrap_or(false))
            .count();
        out.push_str(&format!(
            "\nFold Tree ({} active / {} total)\n",
            active,
            folds.len()
        ));
        if folds.is_empty() {
            out.push_str("  (none)\n");
        }
        let ids: Vec<u64> = folds
            .iter()
            .filter_map(|fold| fold["id"].as_u64())
            .collect();
        let parent_of = |id: u64| -> Option<u64> {
            folds
                .iter()
                .find(|fold| fold["id"].as_u64() == Some(id))
                .and_then(|fold| fold["parent"].as_u64())
        };
        let roots: Vec<u64> = ids
            .iter()
            .copied()
            .filter(|id| match parent_of(*id) {
                Some(parent) => !ids.contains(&parent),
                None => true,
            })
            .collect();
        let children_of = |id: u64| -> Vec<u64> {
            ids.iter()
                .copied()
                .filter(|child| parent_of(*child) == Some(id))
                .collect()
        };
        let mut lines: Vec<String> = Vec::new();
        for root in roots {
            render_fold_node(folds, root, 1, &children_of, &mut lines);
        }
        for line in lines {
            out.push_str(&line);
            out.push('\n');
        }
    }

    if let Some(candidates) = data["candidates"].as_array() {
        out.push_str(&format!("\nCandidates ({})\n", candidates.len()));
        if candidates.is_empty() {
            out.push_str("  (nothing foldable)\n");
        }
        for candidate in candidates {
            out.push_str(&format!(
                "  {}  {} msgs  {} tokens  {}% tool\n",
                candidate["range"].as_str().unwrap_or("?"),
                candidate["msgs"].as_u64().unwrap_or(0),
                candidate["tokens"].as_u64().unwrap_or(0),
                candidate["tool_percent"].as_u64().unwrap_or(0),
            ));
        }
    }

    if let Some(session) = data["session"].as_object() {
        out.push_str(&format!(
            "\nSession\n  {} turns · {} messages\n",
            session.get("turns").and_then(|v| v.as_u64()).unwrap_or(0),
            session.get("messages").and_then(|v| v.as_u64()).unwrap_or(0),
        ));
    }

    if let Some(last_fold) = data["last_fold"].as_u64() {
        let detail = data["folds"]
            .as_array()
            .and_then(|folds| {
                folds
                    .iter()
                    .find(|fold| fold["id"].as_u64() == Some(last_fold))
            })
            .map(|fold| {
                format!(
                    " ({} {}, {})",
                    fold["range"].as_str().unwrap_or("?"),
                    fold["kind"].as_str().unwrap_or("?"),
                    if fold["active"].as_bool().unwrap_or(false) {
                        "active"
                    } else {
                        "superseded"
                    }
                )
            })
            .unwrap_or_default();
        out.push_str(&format!("\nLast fold  f{}{}\n", last_fold, detail));
    } else {
        out.push_str("\nLast fold  none\n");
    }

    out.trim_end().to_string()
}

fn render_fold_node(
    folds: &[serde_json::Value],
    id: u64,
    depth: usize,
    children_of: &dyn Fn(u64) -> Vec<u64>,
    lines: &mut Vec<String>,
) {
    let Some(fold) = folds
        .iter()
        .find(|fold| fold["id"].as_u64() == Some(id))
    else {
        return;
    };
    let indent = "  ".repeat(depth);
    let status = if fold["active"].as_bool().unwrap_or(false) {
        "active".to_string()
    } else {
        match fold["parent"].as_u64() {
            Some(parent) => format!("superseded by f{}", parent),
            None => "inactive".to_string(),
        }
    };
    let origin = if fold["auto"].as_bool().unwrap_or(false) {
        "auto"
    } else {
        "manual"
    };
    lines.push(format!(
        "{}{} {} {} {} {} tok ({} chars) {}",
        indent,
        fold["ref"].as_str().unwrap_or("f?"),
        fold["range"].as_str().unwrap_or("?"),
        fold["kind"].as_str().unwrap_or("?"),
        origin,
        fold["summary_tokens"].as_u64().unwrap_or(0),
        fold["summary_chars"].as_u64().unwrap_or(0),
        status,
    ));
    for child in children_of(id) {
        render_fold_node(folds, child, depth + 1, children_of, lines);
    }
}

impl Agent {
    fn is_context_limit_error(error: &str) -> bool {
        let lower = error.to_lowercase();
        lower.contains("context length")
            || lower.contains("context window")
            || lower.contains("maximum context")
            || lower.contains("max context")
            || lower.contains("token limit")
            || lower.contains("too many tokens")
            || lower.contains("prompt is too long")
            || lower.contains("input is too long")
            || lower.contains("request too large")
            || lower.contains("length limit")
            || lower.contains("maximum tokens")
            || (lower.contains("exceeded") && lower.contains("tokens"))
    }

    /// Best-effort emergency recovery after a context-limit error.
    ///
    /// Performs a synchronous hard compaction and resets provider session state,
    /// allowing the caller to retry the same turn immediately.
    pub(super) fn try_auto_compact_after_context_limit(&mut self, error: &str) -> bool {
        if crate::provider::openai_request::is_openai_encrypted_content_too_large_error(error)
            && self.try_recover_oversized_openai_native_compaction()
        {
            return true;
        }
        // A provider HTTP 413 ("request too large") is a *byte-size* failure
        // driven by inline base64 images, not a token-context overflow. Token
        // accounting deliberately undercounts images, so ordinary compaction
        // would not shrink the payload and the retry would 413 again. Strip
        // oversized images first.
        if self.try_recover_after_payload_too_large(error) {
            return true;
        }
        if self.try_recover_after_image_rejection(error) {
            return true;
        }
        if !Self::is_context_limit_error(error) {
            return false;
        }
        if !self.provider.supports_compaction() && !self.locked_tools_fold_mode {
            return false;
        }

        let context_limit = self.provider.context_window() as u64;
        let compaction = self.registry.compaction();

        let (dropped, usage_pct) = match compaction.try_write() {
            Ok(mut manager) => {
                let (dropped, usage_pct) = {
                    let all_messages = self.session.provider_messages();
                    manager.update_observed_input_tokens(context_limit);
                    let usage_pct = manager.context_usage_with(all_messages) * 100.0;
                    // The provider rejected the request, so the context was at
                    // least the limit even if the local estimate is lower.
                    let pre_tokens = manager.effective_token_count_with(all_messages) as u64;
                    let dropped = match manager.hard_compact_with(all_messages) {
                        Ok(dropped) => dropped,
                        Err(reason) => {
                            logging::warn(&format!(
                                "Context-limit auto-recovery failed: hard compact failed ({})",
                                reason
                            ));
                            return false;
                        }
                    };
                    let post_tokens = manager.token_estimate_with(all_messages) as u64;
                    self.last_recovery_compaction = Some((pre_tokens, post_tokens, dropped));
                    (dropped, usage_pct)
                };
                self.sync_session_compaction_state_from_manager(&manager);
                (dropped, usage_pct)
            }
            Err(_) => {
                logging::warn("Context-limit auto-recovery skipped: compaction manager lock busy");
                return false;
            }
        };

        self.cache_tracker.reset();
        self.kv_cache_monitor.reset();
        self.locked_tools = None;
        self.provider_session_id = None;
        self.session.provider_session_id = None;

        logging::warn(&format!(
            "Context limit exceeded; auto-compacted and retrying (dropped {} messages, usage was {:.1}%)",
            dropped, usage_pct
        ));
        crate::runtime_memory_log::emit_event(
            crate::runtime_memory_log::RuntimeMemoryLogEvent::new(
                "auto_compaction_applied",
                "context_limit_auto_compaction",
            )
            .with_session_id(self.session.id.clone())
            .with_detail(format!(
                "dropped_messages={dropped},usage_pct={usage_pct:.1}"
            ))
            .force_attribution(),
        );

        true
    }

    /// Client notice for the context-limit auto-recovery that just ran,
    /// carrying its measured before/after token counts.
    pub(super) fn take_recovery_compaction_event(&mut self) -> crate::protocol::ServerEvent {
        let stats = self.last_recovery_compaction.take();
        let context_revision = self.context_revision_now();
        crate::protocol::ServerEvent::Compaction {
            trigger: "auto_recovery".to_string(),
            pre_tokens: stats.map(|(pre, _, _)| pre),
            post_tokens: stats.map(|(_, post, _)| post),
            tokens_saved: stats.map(|(pre, post, _)| pre.saturating_sub(post)),
            duration_ms: None,
            messages_dropped: stats.map(|(_, _, dropped)| dropped),
            messages_compacted: None,
            summary_chars: None,
            active_messages: None,
            context_revision,
        }
    }

    /// Best-effort recovery after a provider HTTP 413 "request too large" error.
    ///
    /// This failure is caused by the serialized request body (dominated by inline
    /// base64 images) exceeding the provider's size cap, which is independent of
    /// the token context window. We strip oversized images from the persisted
    /// transcript, oldest-first, down to a conservative byte budget and reset the
    /// provider session/cache so the caller can retry the same turn immediately.
    fn try_recover_after_payload_too_large(&mut self, error: &str) -> bool {
        if !crate::compaction::is_request_payload_too_large_error(error) {
            return false;
        }

        let stripped = self
            .session
            .strip_oversized_images(crate::compaction::PAYLOAD_IMAGE_CHAR_BUDGET);
        if stripped == 0 {
            logging::warn(
                "Request-too-large recovery skipped: no oversized inline images to strip",
            );
            return false;
        }
        self.reset_after_transcript_image_rewrite();

        logging::warn(&format!(
            "Request body exceeded provider size limit; stripped {} oversized inline image(s) and retrying",
            stripped
        ));
        crate::runtime_memory_log::emit_event(
            crate::runtime_memory_log::RuntimeMemoryLogEvent::new(
                "payload_too_large_recovered",
                "request_payload_too_large",
            )
            .with_session_id(self.session.id.clone())
            .with_detail(format!("images_stripped={stripped}"))
            .force_attribution(),
        );

        true
    }

    /// A provider rejected an inline image with a deterministic 400 (bad
    /// media type, undecodable data, a limit jcode does not model). Every
    /// retry would replay the same image, so replace stored images with text
    /// notes and retry once (#1712). The outbound clamp normally prevents
    /// this; this catches provider rules it does not know about.
    fn try_recover_after_image_rejection(&mut self, error: &str) -> bool {
        if !crate::compaction::is_image_rejection_error(error) {
            return false;
        }
        let stripped = self.session.strip_all_images();
        if stripped == 0 {
            return false;
        }
        self.reset_after_transcript_image_rewrite();
        if let Err(err) = self.session.save() {
            logging::warn(&format!(
                "Image-rejection recovery: failed to persist stripped transcript: {err}"
            ));
        }
        logging::warn(&format!(
            "Provider rejected an inline image; replaced {stripped} image(s) with text notes and retrying"
        ));
        crate::runtime_memory_log::emit_event(
            crate::runtime_memory_log::RuntimeMemoryLogEvent::new(
                "image_rejection_recovered",
                "provider_image_rejected",
            )
            .with_session_id(self.session.id.clone())
            .with_detail(format!("images_stripped={stripped}"))
            .force_attribution(),
        );
        true
    }

    /// The transcript's images changed; reseed compaction bookkeeping and
    /// reset provider session/cache state so the retry sends the new payload.
    fn reset_after_transcript_image_rewrite(&mut self) {
        let compaction = self.registry.compaction();
        if let Ok(mut manager) = compaction.try_write() {
            let provider_messages = self.session.messages_for_provider();
            manager.reset();
            manager.set_context_cap_override(self.session.context_cap);
            manager.set_budget(self.provider.context_window());
            if let Some(state) = self.session.compaction.as_ref() {
                manager.restore_persisted_state_with(state, &provider_messages);
            } else {
                manager.seed_restored_messages_with(&provider_messages);
            }
            self.sync_session_compaction_state_from_manager(&manager);
        }

        self.cache_tracker.reset();
        self.kv_cache_monitor.reset();
        self.locked_tools = None;
        self.provider_session_id = None;
        self.session.provider_session_id = None;
    }

    fn try_recover_oversized_openai_native_compaction(&mut self) -> bool {
        let compaction = self.registry.compaction();
        let recovered = match compaction.try_write() {
            Ok(mut manager) => {
                if !manager.discard_oversized_openai_native_compaction() {
                    return false;
                }
                self.sync_session_compaction_state_from_manager(&manager);
                true
            }
            Err(_) => {
                logging::warn(
                    "OpenAI native compaction recovery skipped: compaction manager lock busy",
                );
                false
            }
        };

        if !recovered {
            return false;
        }

        self.cache_tracker.reset();
        self.kv_cache_monitor.reset();
        self.locked_tools = None;
        self.provider_session_id = None;
        self.session.provider_session_id = None;

        logging::warn(
            "OpenAI native compaction payload exceeded provider size limit; discarded native state and retrying with text fallback",
        );
        crate::runtime_memory_log::emit_event(
            crate::runtime_memory_log::RuntimeMemoryLogEvent::new(
                "native_compaction_payload_recovered",
                "openai_encrypted_content_too_large",
            )
            .with_session_id(self.session.id.clone())
            .force_attribution(),
        );

        true
    }

    pub(super) fn effective_context_tokens_from_usage(
        &self,
        input_tokens: u64,
        cache_read_input_tokens: Option<u64>,
        cache_creation_input_tokens: Option<u64>,
    ) -> u64 {
        // Shared heuristic (jcode-compaction-core): keeps the compaction
        // manager's observed-token feed consistent with the client-side
        // context display.
        crate::compaction::effective_context_tokens_from_usage(
            self.provider.name(),
            input_tokens,
            cache_read_input_tokens,
            cache_creation_input_tokens,
        )
    }

    /// Revision of the active context shape, used to stamp wire events whose
    /// payload describes a measurement of that shape.
    pub fn context_revision_now(&self) -> u64 {
        self.registry
            .compaction()
            .try_read()
            .map(|manager| manager.context_revision())
            .unwrap_or(0)
    }

    /// Snapshot of the engine's context accounting for client UIs.
    ///
    /// Pure read of in-memory state: no disk IO, no mutation. Returns `None`
    /// when the compaction manager lock is contended so callers can skip the
    /// event rather than block a stream.
    pub fn context_state_event(&self) -> Option<ServerEvent> {
        let compaction = self.registry.compaction();
        let manager = compaction.try_read().ok()?;
        let messages = self.session.messages_for_provider_uncached();
        let snapshot = manager.context_snapshot_with(&messages);
        Some(context_state_server_event(
            &self.session.id,
            &snapshot,
            self.provider_context_window() as u64,
            context_state_wire_folds(manager.folds()),
        ))
    }

    /// Publish the engine context snapshot to clients on `event_tx`.
    pub(crate) fn send_context_state(
        &self,
        event_tx: &crate::stream_batching::BatchingSender,
    ) {
        if let Some(event) = self.context_state_event() {
            let _ = event_tx.send(event);
        }
    }

    pub(super) fn update_compaction_usage_from_stream(
        &mut self,
        input_tokens: u64,
        cache_read_input_tokens: Option<u64>,
        cache_creation_input_tokens: Option<u64>,
    ) {
        if input_tokens == 0 {
            return;
        }
        let observed = self.effective_context_tokens_from_usage(
            input_tokens,
            cache_read_input_tokens,
            cache_creation_input_tokens,
        );
        let compaction = self.registry.compaction();
        if let Ok(mut manager) = compaction.try_write() {
            manager.observe_input_tokens_from_snapshot(observed);
            manager.push_token_snapshot(observed);
        };
    }

    /// Push an embedding snapshot for the semantic compaction mode.
    /// Called after each assistant turn with a short text snippet.
    /// No-op if the embedding model is unavailable or mode is not semantic.
    pub(super) fn push_embedding_snapshot_if_semantic(&mut self, text: &str) {
        use crate::config::CompactionMode;
        let is_semantic = {
            let compaction = self.registry.compaction();
            compaction
                .try_read()
                .map(|m| m.mode() == CompactionMode::Semantic)
                .unwrap_or(false)
        };
        if !is_semantic {
            return;
        }
        let compaction = self.registry.compaction();
        if let Ok(mut manager) = compaction.try_write() {
            manager.push_embedding_snapshot(text);
        };
    }
}

/// Active folds in the wire shape published with `context_state`.
///
/// Only folds that currently render their summary are published (leaf active),
/// oldest range first, so a client draws one collapsed row per visible fold and
/// never needs to load the session to see what is folded.
pub fn context_state_wire_folds(
    folds: &[jcode_compaction_core::folding::ContextFold],
) -> Vec<crate::protocol::ContextStateFold> {
    let mut active: Vec<&jcode_compaction_core::folding::ContextFold> = folds
        .iter()
        .filter(|fold| fold.is_leaf_active(folds) && !fold.is_compaction_summary)
        .collect();
    active.sort_by_key(|fold| (fold.start, fold.end, fold.id));
    active
        .into_iter()
        .map(|fold| crate::protocol::ContextStateFold {
            id: fold.id,
            start: fold.start,
            end: fold.end,
            kind: fold.kind.as_str().to_string(),
            auto: fold.auto,
            summary_chars: fold.summary.chars().count() as u64,
        })
        .collect()
}

/// Build the wire event that carries the engine's context snapshot.
///
/// Kept as a free function so attach-time and stream-time senders stamp the
/// exact same payload shape.
pub(crate) fn context_state_server_event(
    session_id: &str,
    snapshot: &crate::compaction::ContextSnapshot,
    context_window: u64,
    folds: Vec<crate::protocol::ContextStateFold>,
) -> ServerEvent {
    ServerEvent::ContextState {
        session_id: session_id.to_string(),
        revision: snapshot.revision,
        observed_tokens: snapshot.observed_tokens,
        estimated_tokens: snapshot.estimated_tokens,
        source: snapshot.source.as_str().to_string(),
        calibration: snapshot.calibration,
        limit: snapshot.limit,
        context_window,
        compacted_count: snapshot.compacted_count,
        active_folds: snapshot.active_folds,
        folded_chars_saved: snapshot.folded_chars_saved,
        summary_chars: snapshot.summary_chars,
        buckets: crate::protocol::ContextStateBuckets {
            system: snapshot.buckets.system,
            tools: snapshot.buckets.tools,
            user: snapshot.buckets.user,
            assistant: snapshot.buckets.assistant,
            tool_result: snapshot.buckets.tool_result,
            image: snapshot.buckets.image,
            reasoning: snapshot.buckets.reasoning,
            summaries: snapshot.buckets.summaries,
        },
        folds,
    }
}

#[cfg(test)]
mod manual_compact_tests {
    use super::*;
    use crate::message::{Message, StreamEvent, ToolDefinition};
    use crate::provider::{EventStream, Provider};
    use async_trait::async_trait;
    use std::sync::Mutex as StdMutex;
    use tokio::sync::mpsc as tokio_mpsc;
    use tokio::sync::RwLock;
    use tokio_stream::wrappers::ReceiverStream;

    const SUMMARY: &str = "Folded turns 0 through 17: the session recorded 18 user messages of repeated filler text, each about 500 characters, with no tool calls, no file edits, and no decisions. Total content removed is roughly 9,000 characters.";

    struct SummaryProvider {
        reply: Option<String>,
        prompts: Arc<StdMutex<Vec<String>>>,
    }

    impl SummaryProvider {
        fn replying(text: &str) -> Self {
            Self {
                reply: Some(text.to_string()),
                prompts: Arc::new(StdMutex::new(Vec::new())),
            }
        }

        fn failing() -> Self {
            Self {
                reply: None,
                prompts: Arc::new(StdMutex::new(Vec::new())),
            }
        }
    }

    #[async_trait]
    impl Provider for SummaryProvider {
        async fn complete(
            &self,
            _messages: &[Message],
            _tools: &[ToolDefinition],
            _system: &str,
            _resume_session_id: Option<&str>,
        ) -> anyhow::Result<EventStream> {
            let (_tx, rx) = tokio_mpsc::channel::<anyhow::Result<StreamEvent>>(1);
            Ok(Box::pin(ReceiverStream::new(rx)))
        }

        fn name(&self) -> &str {
            "summary-test"
        }

        fn fork(&self) -> Arc<dyn Provider> {
            Arc::new(Self {
                reply: self.reply.clone(),
                prompts: Arc::new(StdMutex::new(self.prompts.lock().unwrap().clone())),
            })
        }

        fn context_window(&self) -> usize {
            200_000
        }

        fn max_output_tokens(&self) -> u32 {
            8_192
        }

        async fn complete_simple_with_usage(
            &self,
            prompt: &str,
            _system: &str,
        ) -> anyhow::Result<(String, jcode_provider_core::SimpleCompletionUsage)> {
            self.prompts.lock().unwrap().push(prompt.to_string());
            match &self.reply {
                Some(text) => Ok((text.clone(), Default::default())),
                None => Err(anyhow::anyhow!("summarizer offline")),
            }
        }
    }

    fn manager() -> Arc<RwLock<crate::compaction::CompactionManager>> {
        let mut manager = crate::compaction::CompactionManager::new();
        manager.set_mode(crate::config::CompactionMode::ModelDriven);
        manager.set_standard_compaction_enabled(false);
        manager.apply_policy(&crate::config::CompactionPolicy {
            sweep_enabled: Some(true),
            sweep_target_usage: Some(0.95),
            sweep_max_calls_between: Some(64),
            ..Default::default()
        });
        manager.set_fold_keep_recent(2);
        manager.set_fold_keep_candidate_recent(2);
        manager.set_fold_keep_tail_tokens(0);
        Arc::new(RwLock::new(manager))
    }

    fn filler_messages(count: usize) -> Vec<Message> {
        (0..count)
            .map(|index| {
                let filler = "x".repeat(480);
                Message::user(&format!("turn {index} filler {filler}"))
            })
            .collect()
    }

    fn args(words: &[&str]) -> Vec<String> {
        words.iter().map(|word| word.to_string()).collect()
    }

    #[test]
    fn parse_compact_args_covers_every_variant() {
        assert_eq!(
            parse_compact_args(&[]).unwrap(),
            CompactArgs::Fold(ManualCompactRequest::default())
        );
        assert_eq!(
            parse_compact_args(&args(&["--extractive"])).unwrap(),
            CompactArgs::Fold(ManualCompactRequest {
                extractive: true,
                consolidate: false,
                focus: None,
            })
        );
        assert_eq!(
            parse_compact_args(&args(&["consolidate"])).unwrap(),
            CompactArgs::Fold(ManualCompactRequest {
                extractive: false,
                consolidate: true,
                focus: None,
            })
        );
        assert_eq!(
            parse_compact_args(&args(&["database", "migration"])).unwrap(),
            CompactArgs::Fold(ManualCompactRequest {
                extractive: false,
                consolidate: false,
                focus: Some("database migration".to_string()),
            })
        );
        assert_eq!(parse_compact_args(&args(&["status"])).unwrap(), CompactArgs::ModeReport);
        assert_eq!(parse_compact_args(&args(&["mode"])).unwrap(), CompactArgs::ModeReport);
        assert_eq!(
            parse_compact_args(&args(&["mode", "semantic"])).unwrap(),
            CompactArgs::SetMode(crate::config::CompactionMode::Semantic)
        );
        assert!(parse_compact_args(&args(&["--extractive", "focus", "text"])).is_err());
        assert!(parse_compact_args(&args(&["--bogus"])).is_err());
        assert!(parse_compact_args(&args(&["mode", "nonsense"])).is_err());
    }

    #[test]
    fn parse_compact_args_accepts_fold_actions() {
        assert_eq!(
            parse_compact_args(&args(&["unfold", "f12"])).unwrap(),
            CompactArgs::FoldAction(FoldActionRequest {
                action: FoldActionKind::Unfold,
                fold_id: 12,
            })
        );
        assert_eq!(
            parse_compact_args(&args(&["pin", "#7"])).unwrap(),
            CompactArgs::FoldAction(FoldActionRequest {
                action: FoldActionKind::Pin,
                fold_id: 7,
            })
        );
        assert_eq!(
            parse_compact_args(&args(&["unpin", "3"])).unwrap(),
            CompactArgs::FoldAction(FoldActionRequest {
                action: FoldActionKind::Unpin,
                fold_id: 3,
            })
        );
        assert!(parse_compact_args(&args(&["unfold"])).is_err());
        assert!(parse_compact_args(&args(&["pin", "abc"])).is_err());
        assert!(parse_compact_args(&args(&["unfold", "f1", "extra"])).is_err());
    }

    #[tokio::test]
    async fn fold_actions_pin_then_unfold_an_existing_fold() {
        let compaction = manager();
        let messages = filler_messages(20);
        let provider: Arc<dyn Provider> = Arc::new(SummaryProvider::replying(SUMMARY));

        let folded = run_compact_command(&compaction, &provider, &messages, &[], "session-1").await;
        assert!(folded.success, "manual compact failed: {}", folded.message);
        let fold_id = folded.data["folded"][0]["id"].as_u64().expect("fold id");
        let fold_ref = format!("f{fold_id}");

        // `/compact pin f1`: the fold's span is pinned so folding leaves it alone.
        let pinned = run_compact_command(
            &compaction,
            &provider,
            &messages,
            &args(&["pin", &fold_ref]),
            "session-1",
        )
        .await;
        assert!(pinned.success, "pin failed: {}", pinned.message);
        assert_eq!(pinned.data["action"], "pin");
        assert_eq!(pinned.data["fold"]["ref"], fold_ref);
        assert_eq!(pinned.data["pins"].as_array().unwrap().len(), 1);
        assert!(pinned.message.contains("Pinned f"), "{}", pinned.message);

        // `/compact unfold f1`: the originals come back and the fold goes inactive.
        let unfolded = run_compact_command(
            &compaction,
            &provider,
            &messages,
            &args(&["unfold", &fold_ref]),
            "session-1",
        )
        .await;
        assert!(unfolded.success, "unfold failed: {}", unfolded.message);
        assert_eq!(unfolded.data["action"], "unfold");
        assert!(
            unfolded.message.contains("Unfolded f"),
            "{}",
            unfolded.message
        );
        assert!(
            compaction
                .read()
                .await
                .folds()
                .iter()
                .all(|fold| !fold.active),
            "fold should be inactive after unfolding"
        );

        // Unknown fold ids report the reference the user typed.
        let missing = run_compact_command(
            &compaction,
            &provider,
            &messages,
            &args(&["unfold", "f99"]),
            "session-1",
        )
        .await;
        assert!(!missing.success);
        assert!(
            missing.message.contains("No fold f99"),
            "{}",
            missing.message
        );
    }

    #[tokio::test]
    async fn manual_compact_folds_even_when_the_automatic_gate_defers() {
        let compaction = manager();
        let messages = filler_messages(20);
        let provider: Arc<dyn Provider> = Arc::new(SummaryProvider::replying(SUMMARY));

        let decision = {
            let mut guard = compaction.write().await;
            guard.sweep_gate(&messages, 200_000, 8_192, false)
        };
        assert!(
            !decision.is_fold_now(),
            "sweep gate should defer before the manual fold: {decision:?}"
        );

        let outcome = run_compact_command(&compaction, &provider, &messages, &[], "session-1").await;
        assert!(outcome.success, "manual compact failed: {}", outcome.message);
        assert_eq!(outcome.data["fold_count"], 1);
        assert_eq!(outcome.data["folded"][0]["kind"], "model");
        assert!(outcome.message.contains("sweep gate bypassed"));
        assert!(outcome.message.contains("f1"));

        let guard = compaction.read().await;
        assert_eq!(guard.folds().len(), 1);
        assert!(guard.folds()[0].active);
        assert_eq!(guard.pins().len(), 0);
        assert_eq!(guard.folds()[0].kind, FoldKind::Model);
        assert_eq!(guard.folds()[0].summary, SUMMARY);
        drop(guard);
    }

    #[tokio::test]
    async fn manual_compact_focus_is_passed_to_the_model_summary() {
        let compaction = manager();
        let messages = filler_messages(20);
        let provider = Arc::new(SummaryProvider::replying(SUMMARY));
        let provider_dyn: Arc<dyn Provider> = provider.clone();

        let outcome = run_compact_command(
            &compaction,
            &provider_dyn,
            &messages,
            &args(&["focus", "the", "database", "migration"]),
            "session-1",
        )
        .await;
        assert!(outcome.success, "focus compact failed: {}", outcome.message);
        assert_eq!(outcome.data["folded"][0]["kind"], "model");
        assert!(outcome.data["notes"].as_array().unwrap().is_empty());

        let prompts = provider.prompts.lock().unwrap().clone();
        assert_eq!(prompts.len(), 1);
        assert!(
            prompts[0].contains("Focus this summary on: focus the database migration"),
            "focus missing from prompt: {}",
            prompts[0]
        );
    }

    #[tokio::test]
    async fn manual_compact_explains_when_nothing_is_foldable() {
        let compaction = manager();
        let messages = filler_messages(2);
        let provider: Arc<dyn Provider> = Arc::new(SummaryProvider::replying(SUMMARY));

        let outcome = run_compact_command(&compaction, &provider, &messages, &[], "session-1").await;
        assert!(!outcome.success);
        assert!(
            outcome.message.contains("Nothing foldable"),
            "unexpected message: {}",
            outcome.message
        );
        assert_eq!(outcome.data["fold_count"], 0);
        assert!(outcome.data["reason"].is_string());
        let guard = compaction.read().await;
        assert!(guard.folds().is_empty());
    }

    #[tokio::test]
    async fn manual_compact_extractive_flag_skips_the_model() {
        let compaction = manager();
        let messages = filler_messages(20);
        let provider = Arc::new(SummaryProvider::failing());
        let provider_dyn: Arc<dyn Provider> = provider.clone();

        let outcome = run_compact_command(
            &compaction,
            &provider_dyn,
            &messages,
            &args(&["--extractive"]),
            "session-1",
        )
        .await;
        assert!(outcome.success, "extractive compact failed: {}", outcome.message);
        assert_eq!(outcome.data["folded"][0]["kind"], "extractive");
        assert!(outcome.data["notes"].as_array().unwrap().is_empty());
        assert!(provider.prompts.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn manual_compact_falls_back_extractively_when_the_summarizer_fails() {
        let compaction = manager();
        let messages = filler_messages(20);
        let provider: Arc<dyn Provider> = Arc::new(SummaryProvider::failing());

        let outcome = run_compact_command(&compaction, &provider, &messages, &[], "session-1").await;
        assert!(outcome.success, "fallback compact failed: {}", outcome.message);
        assert_eq!(outcome.data["folded"][0]["kind"], "extractive");
        let notes = outcome.data["notes"].as_array().unwrap();
        assert!(
            notes.iter().any(|note| note
                .as_str()
                .unwrap_or_default()
                .contains("Summarizer unavailable")),
            "expected fallback note, got {notes:?}"
        );
    }

    #[tokio::test]
    async fn manual_consolidate_explains_when_there_are_no_active_folds() {
        let compaction = manager();
        let messages = filler_messages(20);
        let provider: Arc<dyn Provider> = Arc::new(SummaryProvider::replying(SUMMARY));

        let outcome = run_compact_command(
            &compaction,
            &provider,
            &messages,
            &args(&["consolidate"]),
            "session-1",
        )
        .await;
        assert!(!outcome.success);
        assert!(
            outcome.message.contains("Nothing to consolidate"),
            "unexpected message: {}",
            outcome.message
        );
        assert!(outcome.message.contains("no active folds"));
    }

    #[tokio::test]
    async fn manual_consolidate_merges_two_adjacent_folds() {
        let compaction = manager();
        let messages = filler_messages(20);
        let provider = Arc::new(SummaryProvider::replying(SUMMARY));
        let provider_dyn: Arc<dyn Provider> = provider.clone();

        {
            let mut guard = compaction.write().await;
            guard.prepare_context_folds(&messages);
            guard
                .compress_context_with("m00001", "m00008", FoldKind::Extractive, String::new(), false)
                .expect("first fold");
            guard
                .compress_context_with("m00009", "m00016", FoldKind::Extractive, String::new(), false)
                .expect("second fold");
            assert_eq!(guard.folds().len(), 2);
        }

        let outcome = run_compact_command(
            &compaction,
            &provider_dyn,
            &messages,
            &args(&["consolidate"]),
            "session-1",
        )
        .await;
        assert!(outcome.success, "consolidate failed: {}", outcome.message);
        assert_eq!(outcome.data["consolidated"]["replaces"], serde_json::json!([1, 2]));
        assert!(outcome.message.contains("Consolidated 2 folds"));

        let guard = compaction.read().await;
        let active: Vec<_> = guard.folds().iter().filter(|fold| fold.active).collect();
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].children.len(), 2);
    }

    #[test]
    fn context_report_matches_the_recall_status_shape() {
        let mut guard = crate::compaction::CompactionManager::new();
        guard.set_mode(crate::config::CompactionMode::ModelDriven);
        guard.set_fold_keep_recent(2);
        guard.set_fold_keep_candidate_recent(2);
        guard.set_fold_keep_tail_tokens(0);
        let messages = filler_messages(40);
        guard.prepare_context_folds(&messages);
        guard
            .compress_context_with("m00001", "m00008", FoldKind::Extractive, String::new(), false)
            .expect("fold");

        let report = context_snapshot_report(&guard, &messages, 200_000, 8_192);
        let context = &report["context"];
        for key in [
            "observed",
            "estimated",
            "effective",
            "limit",
            "source",
            "revision",
            "calibration",
            "folds",
            "saved_chars",
            "summary_chars",
            "compacted_count",
            "context_window",
            "usable_window",
            "token_budget",
            "buckets",
        ] {
            assert!(context.get(key).is_some(), "context missing {key}: {report}");
        }
        assert_eq!(context["context_window"], 200_000u64);
        assert!((context["usable_window"].as_u64().unwrap() as usize) > 0);
        for bucket in [
            "system",
            "tools",
            "user",
            "assistant",
            "tool_result",
            "image",
            "reasoning",
            "summaries",
        ] {
            assert!(
                context["buckets"].get(bucket).is_some(),
                "buckets missing {bucket}"
            );
        }
        assert_eq!(report["folds"].as_array().unwrap().len(), 1);
        assert_eq!(report["folds"][0]["ref"], "f1");
        assert!(report["folds"][0]["range"].is_string());
        assert!(report["pins"].is_array());
        assert!(!report["candidates"].as_array().unwrap().is_empty());
        assert_eq!(report["boundary"]["keep_messages"], 2);
        assert_eq!(report["boundary"]["message_count"], 40);
        assert!(report["boundary"]["first_foldable_ref"].is_string());
        assert_eq!(report["session"]["messages"], 40);
        assert_eq!(report["last_fold"], 1);
        assert!(report["session"]["turns"].is_u64());

        let rendered = render_context_report(&report);
        assert!(rendered.contains("Context Accounting"));
        assert!(rendered.contains("Fold Tree"));
        assert!(rendered.contains("f1"));
        assert!(rendered.contains(" tok ("), "fold rows carry summary tokens");
        assert!(rendered.contains("Candidates"));
    }

    #[test]
    fn autocompact_maps_options_onto_the_sweep_gate_knobs() {
        let compaction = manager();

        let off = run_autocompact_command(&compaction, &args(&["off"]));
        assert!(off.success, "{}", off.message);
        assert_eq!(off.data["sweep_enabled"], serde_json::json!(false));
        assert!(off.message.contains("autocompact updated"));

        let on = run_autocompact_command(&compaction, &args(&["on"]));
        assert_eq!(on.data["sweep_enabled"], serde_json::json!(true));

        let threshold = run_autocompact_command(&compaction, &args(&["threshold", "75%"]));
        assert!(threshold.success, "{}", threshold.message);
        assert!((threshold.data["sweep_target_usage"].as_f64().unwrap() - 0.75).abs() < 1e-6);

        let cut = run_autocompact_command(&compaction, &args(&["cut", "0.4"]));
        assert!(cut.success, "{}", cut.message);
        assert!((cut.data["sweep_min_cut_fraction"].as_f64().unwrap() - 0.4).abs() < 1e-6);

        let calls = run_autocompact_command(&compaction, &args(&["calls", "3"]));
        assert!(calls.success, "{}", calls.message);
        assert_eq!(calls.data["sweep_max_calls_between"], 3);

        let soft = run_autocompact_command(&compaction, &args(&["soft", "1000"]));
        assert!(soft.success, "{}", soft.message);
        assert_eq!(soft.data["sweep_soft_limit_tokens"], 1000);

        let hard = run_autocompact_command(&compaction, &args(&["hard", "2000"]));
        assert!(hard.success, "{}", hard.message);
        assert_eq!(hard.data["sweep_hard_limit_tokens"], 2000);

        let consolidate = run_autocompact_command(&compaction, &args(&["consolidate", "500"]));
        assert!(consolidate.success, "{}", consolidate.message);
        assert_eq!(consolidate.data["sweep_consolidate_summary_tokens"], 500);
        assert!(consolidate.message.contains("soft ceiling: 1000 tokens"));
        assert!(consolidate.message.contains("hard ceiling: 2000 tokens"));
        assert!(consolidate.message.contains("consolidate summaries at: 500 tokens"));

        let configured = {
            let guard = compaction.try_read().expect("manager readable");
            guard.compaction_config().clone()
        };
        assert_eq!(configured.sweep_enabled, true);
        assert!((configured.sweep_target_usage - 0.75).abs() < 1e-6);
        assert_eq!(configured.sweep_max_calls_between, 3);
        assert_eq!(configured.sweep_soft_limit_tokens, 1000);
        assert_eq!(configured.sweep_hard_limit_tokens, 2000);
        assert_eq!(configured.sweep_consolidate_summary_tokens, 500);

        let status = run_autocompact_command(&compaction, &args(&["status"]));
        assert!(status.success);
        assert!(!status.message.contains("autocompact updated"));
        assert!(status.message.contains("75%"));
        assert!(status.message.contains("soft ceiling: 1000 tokens"));
        assert!(status.message.contains("hard ceiling: 2000 tokens"));
        assert!(status.message.contains("consolidate summaries at: 500 tokens"));
        assert_eq!(status.data["sweep_soft_limit_tokens"], 1000);
        assert_eq!(status.data["sweep_hard_limit_tokens"], 2000);
        assert_eq!(status.data["sweep_consolidate_summary_tokens"], 500);

        let off_ceiling = run_autocompact_command(&compaction, &args(&["soft", "0"]));
        assert!(off_ceiling.success, "{}", off_ceiling.message);
        assert_eq!(off_ceiling.data["sweep_soft_limit_tokens"], 0);
        assert!(off_ceiling.message.contains("soft ceiling: off"));

        let invalid = run_autocompact_command(&compaction, &args(&["cut", "2"]));
        assert!(!invalid.success);
        assert!(invalid.message.contains("0.05 and 0.90"));
        let bad_calls = run_autocompact_command(&compaction, &args(&["calls", "0"]));
        assert!(!bad_calls.success);
        let bad_soft = run_autocompact_command(&compaction, &args(&["soft", "lots"]));
        assert!(!bad_soft.success);
        assert!(bad_soft.message.contains("not a whole number"));
        let missing_hard = run_autocompact_command(&compaction, &args(&["hard"]));
        assert!(!missing_hard.success);
        assert!(missing_hard.message.contains("Usage: /autocompact hard <tokens>"));
        let unknown = run_autocompact_command(&compaction, &args(&["bogus"]));
        assert!(!unknown.success);
        assert!(unknown.message.contains("Unknown /autocompact option"));
    }

    #[tokio::test]
    async fn compact_mode_paths_report_and_set_the_manager_mode() {
        let compaction = manager();
        let provider: Arc<dyn Provider> = Arc::new(SummaryProvider::replying(SUMMARY));
        let messages = filler_messages(4);

        let report =
            run_compact_command(&compaction, &provider, &messages, &args(&["status"]), "s").await;
        assert!(report.success);
        assert!(report.message.contains("model_driven"));
        assert!(report.message.contains("autocompact:"));

        let set = run_compact_command(
            &compaction,
            &provider,
            &messages,
            &args(&["mode", "semantic"]),
            "s",
        )
        .await;
        assert!(set.success);
        assert!(set.message.starts_with("✓ Compaction mode → semantic"));
        let guard = compaction.read().await;
        assert_eq!(guard.mode(), crate::config::CompactionMode::Semantic);
    }
}
