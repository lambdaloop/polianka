//! Daemon-owned turn-end continuation for every client. The persisted session
//! policy owns auto-poke and workflow follow-ups, including while disconnected.
//! Clients only control and display this state.
use crate::{
    agent::Agent,
    protocol::{AutoPokeStatus, ServerEvent},
    todo,
};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
};
use tokio::sync::mpsc;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Workflow {
    kind: String,
    plan_only: bool,
    focus: Option<String>,
    active: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum PokePreference {
    /// Auto-poke is enabled for this session.
    Enabled,
    /// User explicitly turned auto-poke off via Ctrl+P or `/poke off`.
    Disabled,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum PokePauseReason {
    /// User interrupted the current turn/follow-up cycle.
    UserCancelled,
    /// Transient runtime/provider error; re-arms on the next user prompt.
    TransientError { summary: String },
    /// Deterministic / non-retryable error; re-arms on the next user prompt.
    NonRetryableError { summary: String },
    /// Provider guardrail refusal stopped the turn.
    GuardrailStop,
    /// Unchanged-todo follow-up budget exhausted for this user cycle.
    BudgetExhausted { attempts: usize },
}

impl PokePauseReason {
    fn label(&self) -> String {
        match self {
            Self::UserCancelled => "cancelled".to_string(),
            Self::TransientError { summary } => format!("transient_error: {summary}"),
            Self::NonRetryableError { summary } => format!("non_retryable_error: {summary}"),
            Self::GuardrailStop => "guardrail_stop".to_string(),
            Self::BudgetExhausted { attempts } => format!("budget_exhausted: {attempts}"),
        }
    }

    fn user_notice(&self) -> String {
        let reason = match self {
            Self::UserCancelled => "turn interrupted".to_string(),
            Self::TransientError { summary } => format!("runtime error ({summary})"),
            Self::NonRetryableError { summary } => format!("non-retryable error ({summary})"),
            Self::GuardrailStop => "provider guardrail stop".to_string(),
            Self::BudgetExhausted { attempts } => {
                format!("{attempts} unchanged follow-up attempts")
            }
        };
        format!(
            "Auto-poke paused after {reason}. Send a new message to resume; Ctrl+P or /poke off disables it."
        )
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
struct LoopState {
    version: u32,
    preference: PokePreference,
    paused: Option<PokePauseReason>,
    workflow: Option<Workflow>,
    policy: todo::followup::FollowUpPolicy,
    turns: u64,
    last_notice: Option<String>,
}

impl Default for LoopState {
    fn default() -> Self {
        Self {
            version: 2,
            preference: PokePreference::Disabled,
            paused: None,
            workflow: None,
            policy: todo::followup::FollowUpPolicy::new(false),
            turns: 0,
            last_notice: None,
        }
    }
}

#[derive(Clone, Debug)]
pub(super) struct AutoPokeUpdate {
    pub session_id: String,
    pub status: AutoPokeStatus,
    pub notice: Option<String>,
}

impl AutoPokeUpdate {
    pub fn event(&self) -> ServerEvent {
        ServerEvent::AutoPokeChanged {
            session_id: Some(self.session_id.clone()),
            status: self.status.clone(),
            notice: self.notice.clone(),
        }
    }
}

impl LoopState {
    fn effective_enabled(&self) -> bool {
        (self.preference == PokePreference::Enabled
            || self
                .workflow
                .as_ref()
                .is_some_and(|workflow| workflow.active))
            && self.paused.is_none()
    }

    fn sync_policy_enabled(&mut self) {
        // `set_enabled` only gates arming; it preserves persisted budgets, so a
        // pause can disable poking without erasing retry history.
        self.policy.set_enabled(self.effective_enabled());
    }

    fn status(&self) -> AutoPokeStatus {
        let workflow_active = self
            .workflow
            .as_ref()
            .is_some_and(|workflow| workflow.active);
        AutoPokeStatus {
            preference_enabled: self.preference == PokePreference::Enabled,
            effective_enabled: self.effective_enabled(),
            pause_reason: self.paused.as_ref().map(PokePauseReason::label),
            workflow_active,
        }
    }

    fn update(&self, session_id: &str, notice: Option<String>) -> AutoPokeUpdate {
        AutoPokeUpdate {
            session_id: session_id.to_string(),
            status: self.status(),
            notice,
        }
    }
}

fn state_lock() -> &'static Mutex<()> {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
}

fn state_path_at(root: &Path, session_id: &str) -> Result<PathBuf> {
    if session_id.is_empty()
        || !session_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        bail!("Invalid runtime session ID");
    }
    Ok(root.join("remote-loops").join(format!("{session_id}.json")))
}

fn state_path(session_id: &str) -> Result<PathBuf> {
    state_path_at(&crate::storage::jcode_dir()?, session_id)
}

fn truncate_summary(text: &str) -> String {
    const LIMIT: usize = 180;
    let compact = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if compact.chars().count() <= LIMIT {
        compact
    } else {
        let mut summary: String = compact.chars().take(LIMIT.saturating_sub(3)).collect();
        summary.push_str("...");
        summary
    }
}

#[derive(Deserialize)]
struct LegacyLoopState {
    #[serde(default)]
    poke_enabled: bool,
    #[serde(default)]
    workflow: Option<Workflow>,
    #[serde(default)]
    policy: todo::followup::FollowUpPolicy,
    #[serde(default)]
    turns: u64,
    #[serde(default)]
    last_notice: Option<String>,
}

fn read_state(path: &Path) -> Result<LoopState> {
    if !path.exists() {
        return Ok(LoopState::default());
    }
    let value: Value =
        crate::storage::read_json(path).context("Cannot read persisted remote loop state")?;
    let version = value.get("version").and_then(Value::as_u64).unwrap_or(1);
    let mut state = match version {
        1 => {
            let legacy: LegacyLoopState = serde_json::from_value(value)
                .context("Cannot decode legacy persisted remote loop state")?;
            let (preference, paused) = if legacy.poke_enabled {
                (PokePreference::Enabled, None)
            } else if let Some(notice) = legacy
                .last_notice
                .as_deref()
                .filter(|notice| notice.starts_with("Paused after runtime error:"))
            {
                (
                    PokePreference::Enabled,
                    Some(PokePauseReason::TransientError {
                        summary: truncate_summary(
                            notice.trim_start_matches("Paused after runtime error:"),
                        ),
                    }),
                )
            } else {
                (PokePreference::Disabled, None)
            };
            LoopState {
                version: 2,
                preference,
                paused,
                workflow: legacy.workflow,
                policy: legacy.policy,
                turns: legacy.turns,
                last_notice: legacy.last_notice,
            }
        }
        2 => serde_json::from_value(value).context("Cannot decode persisted remote loop state")?,
        other => bail!("Unsupported remote loop state version {other}"),
    };
    state.version = 2;
    state.sync_policy_enabled();
    Ok(state)
}

/// Initialize daemon continuation once for any session. Never re-arm an explicit
/// /poke off or reset persisted retry budgets when another client attaches.
pub(super) fn initialize_remote_session(session_id: &str, enabled: bool) -> Result<()> {
    let _lock = state_lock().lock().unwrap_or_else(|p| p.into_inner());
    let path = state_path(session_id)?;
    if path.exists() {
        // Canonicalize and migrate v1 state in place without resetting budgets.
        let state = read_state(&path)?;
        crate::storage::write_json(&path, &state)?;
        return Ok(());
    }
    let mut state = LoopState {
        preference: if enabled {
            PokePreference::Enabled
        } else {
            PokePreference::Disabled
        },
        policy: todo::followup::FollowUpPolicy::new(enabled),
        ..Default::default()
    };
    state.sync_policy_enabled();
    crate::storage::write_json(&path, &state)?;
    Ok(())
}

fn update_state<T>(
    session_id: &str,
    action: impl FnOnce(&mut LoopState) -> Result<T>,
) -> Result<T> {
    let _lock = state_lock().lock().unwrap_or_else(|p| p.into_inner());
    let path = state_path(session_id)?;
    let mut state = read_state(&path)?;
    let value = action(&mut state)?;
    state.version = 2;
    state.sync_policy_enabled();
    crate::storage::write_json(&path, &state)?;
    Ok(value)
}

fn update_existing_state<T>(
    session_id: &str,
    action: impl FnOnce(&mut LoopState) -> Result<T>,
) -> Result<Option<T>> {
    let _lock = state_lock().lock().unwrap_or_else(|p| p.into_inner());
    let path = state_path(session_id)?;
    if !path.exists() {
        return Ok(None);
    }
    let mut state = read_state(&path)?;
    let value = action(&mut state)?;
    state.version = 2;
    state.sync_policy_enabled();
    crate::storage::write_json(&path, &state)?;
    Ok(Some(value))
}

/// A real user prompt clears transient cycle pauses and restores per-cycle
/// follow-up budgets. Explicit `/poke off` remains sticky.
pub(super) fn on_user_message(session_id: &str) -> Option<AutoPokeUpdate> {
    update_existing_state(session_id, |state| {
        if state.preference != PokePreference::Enabled {
            return Ok(None);
        }
        let before = state.clone();
        state.paused = None;
        state.policy.reset_cycle_budgets();
        state.last_notice = None;
        state.sync_policy_enabled();
        if *state == before {
            Ok(None)
        } else {
            Ok(Some(state.update(session_id, None)))
        }
    })
    .ok()
    .flatten()
    .flatten()
}

/// Cancelling a turn pauses only the current follow-up cycle. The user's
/// explicit preference is left intact so the next prompt can resume.
pub(super) fn on_user_cancel(session_id: &str) -> Option<AutoPokeUpdate> {
    update_existing_state(session_id, |state| {
        let effective_before = state.preference == PokePreference::Enabled
            || state
                .workflow
                .as_ref()
                .is_some_and(|workflow| workflow.active);
        if !effective_before || state.paused.is_some() {
            return Ok(None);
        }
        state.paused = Some(PokePauseReason::UserCancelled);
        state.sync_policy_enabled();
        let notice = state.paused.as_ref().map(PokePauseReason::user_notice);
        state.last_notice = notice.clone();
        Ok(Some(state.update(session_id, notice)))
    })
    .ok()
    .flatten()
    .flatten()
}

/// A background task completing may unblock todos that were deferred.
pub(super) fn on_external_unblock(session_id: &str) -> Option<AutoPokeUpdate> {
    update_existing_state(session_id, |state| {
        let before = state.clone();
        if matches!(state.paused, Some(PokePauseReason::BudgetExhausted { .. })) {
            state.paused = None;
        }
        state.sync_policy_enabled();
        if *state == before {
            Ok(None)
        } else {
            Ok(Some(state.update(session_id, None)))
        }
    })
    .ok()
    .flatten()
    .flatten()
}

pub(super) fn handles(command: &str) -> bool {
    matches!(command, "poke" | "improve" | "refactor" | "fix")
}

fn status_data(session_id: &str, state: &LoopState) -> Result<Value> {
    let todos = todo::load_todos(session_id)?;
    let status = state.status();
    let budget = state.policy.incomplete_budget();
    Ok(json!({
        "session_id": session_id,
        "poke_enabled": state.preference == PokePreference::Enabled,
        "preference": state.preference,
        "effective_enabled": status.effective_enabled,
        "paused": state.paused,
        "pause_reason": status.pause_reason,
        "auto_poke": status,
        "incomplete_budget": {
            "attempts": budget.attempts(),
            "max_attempts": budget.max_attempts(),
        },
        "workflow": state.workflow,
        "turns": state.turns,
        "last_notice": state.last_notice,
        "todos": todos,
        "server_owned": true
    }))
}

/// Read-only status for History snapshots. Never creates a state file.
pub(super) fn auto_poke_status(session_id: &str) -> Option<AutoPokeStatus> {
    let path = state_path(session_id).ok()?;
    if !path.exists() {
        return None;
    }
    read_state(&path).ok().map(|state| state.status())
}

fn status_result(session_id: &str, state: &LoopState) -> Result<(Value, String)> {
    let data = status_data(session_id, state)?;
    Ok((data.clone(), serde_json::to_string_pretty(&data)?))
}

/// Status and stop do not need the Agent mutex. A user can disarm a loop while
/// its current model/tool turn is running. Stopping never cancels unrelated work.
pub(super) fn control(
    session_id: &str,
    command: &str,
    args: &[String],
) -> Result<Option<(Value, String)>> {
    if !matches!(command, "poke" | "improve" | "refactor") {
        return Ok(None);
    }
    let [action] = args else {
        return Ok(None);
    };
    if action == "status" {
        let _lock = state_lock().lock().unwrap_or_else(|p| p.into_inner());
        return status_result(session_id, &read_state(&state_path(session_id)?)?).map(Some);
    }
    if command == "poke" && action == "on" {
        return update_state(session_id, |state| {
            state.preference = PokePreference::Enabled;
            state.paused = None;
            state.policy.reset_cycle_budgets();
            state.sync_policy_enabled();
            let message = "Daemon auto-poke enabled. Continuation will be checked at the next turn boundary. Use /poke to continue now.".to_string();
            state.last_notice = Some(message.clone());
            let data = status_data(session_id, state)?;
            Ok(Some((data, message)))
        });
    }
    if !matches!(action.as_str(), "off" | "stop") {
        return Ok(None);
    }
    update_state(session_id, |state| {
        if command == "poke" {
            state.preference = PokePreference::Disabled;
            state.paused = None;
            if let Some(workflow) = state.workflow.as_mut() {
                workflow.active = false;
            }
        } else if let Some(workflow) = state.workflow.as_mut().filter(|w| w.kind == command) {
            // Stopping a workflow keeps the user's auto-poke preference; sync
            // below derives the effective policy without split-brain.
            workflow.active = false;
        } else {
            return status_result(session_id, state).map(Some);
        }
        state.sync_policy_enabled();
        state.last_notice = Some(format!(
            "Stopped /{command} at the next turn boundary. The current turn is not cancelled."
        ));
        let data = status_data(session_id, state)?;
        Ok(Some((
            data,
            state.last_notice.as_deref().unwrap_or("").to_owned(),
        )))
    })
}

fn launch_prompt(workflow: &Workflow, resume: bool) -> String {
    let aim = if workflow.kind == "refactor" {
        "behavior-preserving refactors, module boundaries, dead code and test isolation"
    } else {
        "high-leverage reliability, UX, tests and measurable performance improvements"
    };
    let focus = workflow
        .focus
        .as_deref()
        .unwrap_or("the repository's highest-leverage safe opportunities");
    let execution = if workflow.plan_only {
        "Plan only. Do not edit files, apply patches, or change git state. Stop after a ranked plan and rationale."
    } else {
        "Implement the strongest safe items and validate meaningful changes. Reassess after each batch. Stop at diminishing returns, do not invent busywork or perform speculative rewrites."
    };
    let review = if workflow.kind == "refactor" && !workflow.plan_only {
        " After a meaningful batch, get one independent read-only review, explicitly forbidding edits or git changes, then address valid findings."
    } else {
        ""
    };
    format!(
        "{} server-owned {} workflow in this session. Inspect the current code and git state. Focus: {focus}. Prioritize {aim}. Read existing todos before updating them into a ranked, scoped plan of 3-7 worthwhile items. {execution}{review} Preserve unrelated work and accurately maintain the todo state.",
        if resume {
            "Resume the persisted"
        } else {
            "Start a"
        },
        workflow.kind
    )
}

/// Structured execution, never arbitrary slash-prompt fallthrough. next_prompt
/// is a server-generated work item that the runtime dispatcher launches on the
/// remote Agent using its normal turn lifecycle after dropping the Agent lock.
pub(super) async fn execute(
    agent: &mut Agent,
    command: &str,
    args: &[String],
) -> Result<(Value, String)> {
    let session_id = agent.session_id().to_string();
    if let Some(result) = control(&session_id, command, args)? {
        return Ok(result);
    }
    if command == "fix" {
        if !args.is_empty() {
            bail!("Usage: /fix");
        }
        let data = agent.recover_runtime_context()?;
        let message = format!(
            "Recovered remote runtime context in session `{session_id}` without clearing history. Repaired {} missing tool outputs and reset provider resume/cache state. {}",
            data["repaired_tool_outputs"],
            data["compaction_message"].as_str().unwrap_or("")
        );
        return Ok((data, message));
    }
    if command == "poke" {
        if !args.is_empty()
            && args != ["on".to_string()]
            && args != ["continue".to_string()]
            && args != ["resume".to_string()]
        {
            bail!("Usage: /poke [on|off|status|continue]");
        }
        return update_state(&session_id, |state| {
            state.preference = PokePreference::Enabled;
            state.paused = None;
            // /poke is an explicit restart, not an implicit budget reset after
            // every model turn. Circuit breakers survive ordinary turns/reload.
            state.policy.reset_cycle_budgets();
            state.sync_policy_enabled();
            state.last_notice = None;
            let snapshot = snapshot(&session_id)?;
            let decision = state.policy.decide(&snapshot);
            apply_effects(&session_id, &decision.effects)?;
            let next_prompt = decision.follow_up.as_ref().map(|f| f.message.clone());
            if let Some(followup) = decision.follow_up {
                state.last_notice = Some(followup.notice);
            }
            let mut data = status_data(&session_id, state)?;
            if let Some(prompt) = next_prompt {
                data["next_prompt"] = json!(prompt);
            }
            let message = state.last_notice.clone().unwrap_or_else(|| {
                "Remote poke enabled. No actionable todo continuation is needed.".into()
            });
            Ok((data, message))
        });
    }
    if !matches!(command, "improve" | "refactor") {
        bail!("Unsupported remote loop command: {command}");
    }
    let resume = args
        .first()
        .is_some_and(|a| matches!(a.as_str(), "resume" | "continue"));
    if args.len() > 1
        && args.first().is_some_and(|a| {
            matches!(
                a.as_str(),
                "status" | "stop" | "off" | "resume" | "continue"
            )
        })
    {
        bail!("Usage: /{command} [focus|plan [focus]|resume|status|stop]");
    }
    update_state(&session_id, |state| {
        if resume {
            let workflow = state
                .workflow
                .as_mut()
                .filter(|w| w.kind == command)
                .context("No persisted workflow of this kind to resume. Start one first.")?;
            workflow.active = true;
        } else {
            let plan_only = args.first().is_some_and(|a| a == "plan");
            let focus_args = if plan_only { &args[1..] } else { args };
            let focus = (!focus_args.is_empty()).then(|| focus_args.join(" "));
            state.workflow = Some(Workflow {
                kind: command.into(),
                plan_only,
                focus,
                active: true,
            });
        }
        state.paused = None;
        let plan_only = state
            .workflow
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("Workflow was not initialized"))?
            .plan_only;
        // A newly started/resumed workflow gets a fresh budget cycle. Pausing
        // or stopping a workflow does not rewrite the user's poke preference.
        state.policy.reset_cycle_budgets();
        if !plan_only {
            state.policy.set_enabled(true);
        }
        state.sync_policy_enabled();
        let workflow = state
            .workflow
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("Workflow was not initialized"))?;
        let prompt = launch_prompt(workflow, resume);
        state.last_notice = Some(format!(
            "{} remote /{command}{} workflow.",
            if resume { "Resumed" } else { "Started" },
            if workflow.plan_only { " planning" } else { "" }
        ));
        let mut data = status_data(&session_id, state)?;
        data["next_prompt"] = json!(prompt);
        Ok((data, state.last_notice.as_deref().unwrap_or("").to_owned()))
    })
}

fn snapshot(session_id: &str) -> Result<todo::followup::TodoSnapshot> {
    Ok(todo::store::load_snapshot(
        &crate::storage::jcode_dir()?,
        session_id,
    ))
}

fn apply_effects(session_id: &str, effects: &todo::followup::TodoEffects) -> Result<()> {
    if effects.clear_gate_observations {
        todo::clear_gate_observations(session_id)?;
    }
    if effects.mark_long_session_review_delivered {
        todo::take_long_session_review_if_due(session_id)?;
    }
    Ok(())
}

fn next_followup(
    state: &mut LoopState,
    snapshot: &todo::followup::TodoSnapshot,
) -> todo::followup::Decision {
    // Budget exhaustion is a function of the current todo fingerprint: real
    // progress starts a new cycle without waiting for a user prompt.
    if matches!(state.paused, Some(PokePauseReason::BudgetExhausted { .. })) {
        state.paused = None;
    }
    state.sync_policy_enabled();
    if state.paused.is_some()
        || state
            .workflow
            .as_ref()
            .is_some_and(|workflow| workflow.active && workflow.plan_only)
    {
        return todo::followup::Decision {
            skip_reason: Some(todo::followup::SkipReason::Disabled),
            ..Default::default()
        };
    }
    let decision = state.policy.decide_after_turn(snapshot, true);
    if let Some(todo::followup::SkipReason::IncompleteBudgetExhausted { attempts, .. }) =
        &decision.skip_reason
    {
        state.paused = Some(PokePauseReason::BudgetExhausted {
            attempts: *attempts,
        });
    }
    state.turns += u64::from(decision.follow_up.is_some());
    state.last_notice = decision
        .follow_up
        .as_ref()
        .map(|f| f.notice.clone())
        .or_else(|| decision.notice.clone());
    state.sync_policy_enabled();
    decision
}

/// Run inside the server turn task before releasing its processing guard. Never
/// recursively invokes turn_failover, and rereads durable state each turn so
/// stop/status work from another connection while a model/tool is busy.
/// Pause the current follow-up cycle after a terminal turn error without
/// changing the user's persisted preference. Re-arms on the next user prompt.
pub(super) fn pause_after_turn_error(
    session_id: &str,
    agent: &Agent,
    error: &anyhow::Error,
) -> Option<AutoPokeUpdate> {
    let message = format!("{error}");
    let lower = message.to_ascii_lowercase();
    let reason = if agent.graceful_shutdown_signal().is_set()
        || lower.contains("cancel")
        || lower.contains("interrupt")
        || lower.contains("aborted")
    {
        PokePauseReason::UserCancelled
    } else if crate::auto_poke_errors::is_non_retryable_auto_poke_error(&message)
        || crate::auto_poke_errors::is_fatal_model_endpoint_error(&message)
    {
        PokePauseReason::NonRetryableError {
            summary: truncate_summary(&message),
        }
    } else {
        PokePauseReason::TransientError {
            summary: truncate_summary(&message),
        }
    };
    update_existing_state(session_id, |state| {
        let effective = state.preference == PokePreference::Enabled
            || state
                .workflow
                .as_ref()
                .is_some_and(|workflow| workflow.active);
        if !effective {
            return Ok(None);
        }
        let notice = reason.user_notice();
        state.paused = Some(reason.clone());
        if matches!(
            reason,
            PokePauseReason::UserCancelled | PokePauseReason::NonRetryableError { .. }
        ) && let Some(workflow) = state.workflow.as_mut()
        {
            workflow.active = false;
        }
        state.last_notice = Some(notice.clone());
        state.sync_policy_enabled();
        Ok(Some(state.update(session_id, Some(notice))))
    })
    .ok()
    .flatten()
    .flatten()
}

#[cfg(test)]
pub(super) async fn run_followups(
    agent: &mut Agent,
    event_tx: mpsc::UnboundedSender<ServerEvent>,
) -> Result<()> {
    let lease = agent.claim_server_turn()?;
    run_reserved_followups(agent, &lease, event_tx).await
}

pub(super) async fn run_reserved_followups(
    agent: &mut Agent,
    lease: &crate::agent::TurnLease,
    event_tx: mpsc::UnboundedSender<ServerEvent>,
) -> Result<()> {
    agent.validate_server_turn(lease)?;
    let session_id = agent.session_id().to_string();
    initialize_remote_session(&session_id, crate::config::config().features.auto_poke)?;
    let send_runtime_notification = |event_tx: &mpsc::UnboundedSender<ServerEvent>,
                                     message: String| {
        let _ = event_tx.send(ServerEvent::Notification {
            from_session: "runtime".into(),
            from_name: Some("daemon continuation".into()),
            notification_type: crate::protocol::NotificationType::Message {
                scope: Some("runtime".into()),
                channel: None,
                tldr: None,
            },
            message,
        });
    };
    // Bound retries by unchanged todo state, not total productive turns. A long
    // cloud campaign can legitimately make progress across hundreds of turns.
    // The persisted policy still limits no-progress retries and quality gates.
    loop {
        if agent.graceful_shutdown_signal().is_set() {
            crate::logging::info(&format!(
                "AUTO_POKE_DECISION owner=daemon session={session_id} action=defer reason=graceful_shutdown"
            ));
            return Ok(());
        }
        if agent.has_soft_interrupts() {
            crate::logging::info(&format!(
                "AUTO_POKE_DECISION owner=daemon session={session_id} action=defer reason=pending_soft_interrupt"
            ));
            return Ok(());
        }
        if agent.last_turn_guardrail_stop() {
            let update = update_state(&session_id, |state| {
                let reason = PokePauseReason::GuardrailStop;
                let notice = reason.user_notice();
                state.paused = Some(reason);
                state.last_notice = Some(notice.clone());
                state.sync_policy_enabled();
                Ok(state.update(&session_id, Some(notice)))
            })?;
            crate::logging::info(&format!(
                "AUTO_POKE_DECISION owner=daemon session={session_id} action=pause reason=guardrail_stop"
            ));
            let _ = event_tx.send(update.event());
            if let Some(notice) = update.notice {
                send_runtime_notification(&event_tx, notice);
            }
            return Ok(());
        }
        let mut snapshot = snapshot(&session_id)?;
        // Preserve await_dependency running tasks loaded from durable todo state
        // and merge live background tasks for this session without duplicates.
        let mut running: std::collections::BTreeSet<String> =
            snapshot.running_background_tasks.iter().cloned().collect();
        running.extend(
            crate::background::global()
                .list()
                .await
                .into_iter()
                .filter(|task| {
                    task.session_id == session_id
                        && matches!(task.status, crate::bus::BackgroundTaskStatus::Running)
                })
                .map(|task| task.task_id),
        );
        snapshot.running_background_tasks = running.into_iter().collect();
        let (decision, update) = update_state(&session_id, |state| {
            state
                .policy
                .set_gate_digest_enabled(crate::config::config().features.todo_gate_digest);
            let decision = next_followup(state, &snapshot);
            let update = state.update(&session_id, decision.notice.clone());
            Ok((decision, update))
        })?;
        apply_effects(&session_id, &decision.effects)?;
        let Some(followup) = decision.follow_up else {
            let reason = decision
                .skip_reason
                .as_ref()
                .map(|reason| reason.label())
                .unwrap_or_else(|| "none".to_string());
            let action = if update.status.pause_reason.is_some() {
                "pause"
            } else {
                "skip"
            };
            crate::logging::info(&format!(
                "AUTO_POKE_DECISION owner=daemon session={session_id} action={action} reason={reason}"
            ));
            if let Some(notice) = decision.notice {
                crate::logging::info(&format!(
                    "Remote continuation paused for session {session_id}: {notice}"
                ));
                if update.status.pause_reason.is_some() {
                    let _ = event_tx.send(update.event());
                }
                send_runtime_notification(&event_tx, notice);
            }
            return Ok(());
        };
        if agent.graceful_shutdown_signal().is_set() || agent.has_soft_interrupts() {
            crate::logging::info(&format!(
                "AUTO_POKE_DECISION owner=daemon session={session_id} action=defer reason=pending_user_input"
            ));
            return Ok(());
        }
        // Publish continuation as progress, never a terminal event. Every
        // observer sees the same harness decision without dispatching a poke.
        send_runtime_notification(&event_tx, followup.notice.clone());
        crate::logging::info(&format!(
            "AUTO_POKE_DECISION owner=daemon session={session_id} action=continue kind={:?}",
            followup.kind
        ));
        // Persisted budgets are committed before the request. A daemon restart
        // cannot turn a failing continuation into an unlimited retry loop.
        let result = super::client_lifecycle::process_reserved_message_streaming_mpsc(
            agent,
            lease,
            &followup.message,
            Vec::new(),
            None,
            event_tx.clone(),
        )
        .await;
        let result = super::turn_failover::retry_turn_with_server_failover(
            agent,
            lease,
            result,
            None,
            event_tx.clone(),
        )
        .await;
        if let Err(error) = &result
            && let Some(update) = pause_after_turn_error(&session_id, agent, error)
        {
            let label = update.status.pause_reason.as_deref().unwrap_or("error");
            crate::logging::info(&format!(
                "AUTO_POKE_DECISION owner=daemon session={session_id} action=pause reason={label} error={error}"
            ));
            let _ = event_tx.send(update.event());
            if let Some(notice) = update.notice {
                send_runtime_notification(&event_tx, notice);
            }
        }
        result?;
    }
}

#[cfg(test)]
#[path = "runtime_ssh_loops_tests.rs"]
mod tests;
