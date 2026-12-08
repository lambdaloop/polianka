#![cfg_attr(test, allow(clippy::await_holding_lock))]

//! Background schedule delivery runner.
//!
//! Spawned by the server. Delivers due `schedule` tool items (live session
//! notification, headless resume, or a spawned child session) and services
//! supervisor `schedule_fired` requests. There are no autonomous cycles.

use crate::agent::Agent;
use crate::ambient::{self, AmbientManager, ScheduleTarget, ScheduledItem};
use crate::logging;
use crate::provider::Provider;
use crate::session::Session;
use crate::tool;
use chrono::Utc;
use std::sync::Arc;
use tokio::sync::{Notify, RwLock};

const MAX_IDLE_POLL_SECS: u64 = 30;

/// Result of [`AmbientRunnerHandle::fire_scheduled`].
pub(crate) use crate::server::supervisor_link::ScheduleFireResult as FireResult;

/// How long past due a direct item may sit while the supervisor link is up
/// before the local loop delivers it itself. Covers a lost `schedule.create`
/// or an error reply to `schedule_fired` (Elixir retries only after the next
/// hello). The claim by id keeps delivery exactly once.
const SUPERVISOR_FALLBACK_GRACE_SECS: i64 = 90;

/// Due direct items to deliver locally and the next local due time. When the
/// supervisor fires schedules, only items more than
/// [`SUPERVISOR_FALLBACK_GRACE_SECS`] overdue are taken (claimed by id), and the
/// next due time is shifted by the same grace. With schedules records-only
/// (`new`) the supervisor's wanted rows are the only firing path: nothing is
/// taken locally.
fn take_local_direct_items(
    mgr: &mut AmbientManager,
    fired_by_supervisor: bool,
    records_only: bool,
) -> (Vec<ScheduledItem>, Option<chrono::DateTime<Utc>>) {
    if fired_by_supervisor && records_only {
        return (Vec::new(), None);
    }
    if fired_by_supervisor {
        let grace = chrono::Duration::seconds(SUPERVISOR_FALLBACK_GRACE_SECS);
        let cutoff = Utc::now() - grace;
        let overdue: Vec<String> = mgr
            .queue()
            .items()
            .iter()
            .filter(|item| item.target.is_direct_delivery() && item.scheduled_for <= cutoff)
            .map(|item| item.id.clone())
            .collect();
        let mut ready = Vec::new();
        for id in overdue {
            match mgr.cancel_schedule(&id) {
                Ok(Some(item)) => {
                    logging::warn(&format!(
                        "Ambient runner: supervisor did not fire scheduled task {} within {}s; delivering locally",
                        id, SUPERVISOR_FALLBACK_GRACE_SECS
                    ));
                    ready.push(item);
                }
                Ok(None) => {}
                Err(e) => logging::error(&format!(
                    "Ambient runner: failed to claim overdue scheduled task {}: {}",
                    id, e
                )),
            }
        }
        let next_due = mgr
            .queue()
            .items()
            .iter()
            .filter(|item| item.target.is_direct_delivery())
            .map(|item| item.scheduled_for + grace)
            .min();
        return (ready, next_due);
    }
    let ready = mgr.take_ready_direct_items();
    let next_due = mgr
        .queue()
        .items()
        .iter()
        .filter(|item| item.target.is_direct_delivery())
        .map(|item| item.scheduled_for)
        .min();
    (ready, next_due)
}

/// Removes the direct-delivery item `id` from the queue. `None` when no
/// such item is queued; an ambient item with that id is left alone.
fn claim_direct_item(id: &str) -> anyhow::Result<Option<ScheduledItem>> {
    let mut manager = AmbientManager::new()?;
    let is_direct = manager
        .queue()
        .items()
        .iter()
        .any(|item| item.id == id && item.target.is_direct_delivery());
    if !is_direct {
        return Ok(None);
    }
    manager.cancel_schedule(id)
}
/// Shared schedule-runner state, accessible from the server.
#[derive(Clone)]
pub struct AmbientRunnerHandle {
    inner: Arc<AmbientRunnerInner>,
}

struct AmbientRunnerInner {
    /// Wake notify (nudge the loop to re-check sooner)
    wake_notify: Notify,
    /// Whether the runner loop is active
    running: RwLock<bool>,
}

impl Default for AmbientRunnerHandle {
    fn default() -> Self {
        Self::new()
    }
}

impl AmbientRunnerHandle {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(AmbientRunnerInner {
                wake_notify: Notify::new(),
                running: RwLock::new(false),
            }),
        }
    }

    /// Nudge the loop to check sooner (e.g. after a schedule is created).
    pub fn nudge(&self) {
        self.inner.wake_notify.notify_one();
    }

    /// Check if the runner loop is active.
    pub async fn is_running(&self) -> bool {
        *self.inner.running.read().await
    }

    async fn wait_for_request_done(
        client: &mut crate::server::Client,
        request_id: u64,
    ) -> anyhow::Result<()> {
        loop {
            match client.read_event().await? {
                crate::protocol::ServerEvent::Done { id } if id == request_id => return Ok(()),
                crate::protocol::ServerEvent::Error { id, message, .. } if id == request_id => {
                    anyhow::bail!(message)
                }
                _ => continue,
            }
        }
    }

    async fn notify_live_session(&self, session_id: &str, message: &str) -> anyhow::Result<()> {
        let mut client = crate::server::Client::connect().await?;
        let request_id = client.notify_session(session_id, message).await?;
        Self::wait_for_request_done(&mut client, request_id).await
    }

    async fn resume_dead_session_with_reminder(
        &self,
        provider: &Arc<dyn Provider>,
        item: &ScheduledItem,
        session_id: &str,
    ) -> anyhow::Result<()> {
        let session = Session::load(session_id)?;
        let cycle_provider = provider.fork();
        let registry = tool::Registry::new(cycle_provider.clone()).await;
        if session.is_canary {
            registry.register_selfdev_tools().await;
        }

        let mut agent = Agent::new(cycle_provider, registry);
        agent.set_debug(session.is_debug);
        agent.restore_session(session_id)?;

        let reminder = ambient::format_scheduled_session_message(item);
        let _ = agent
            .run_once_capture_with_display_role(
                &reminder,
                Some(crate::session::StoredDisplayRole::System),
            )
            .await?;
        agent.mark_closed();
        Ok(())
    }

    async fn spawn_session_for_scheduled_item(
        &self,
        provider: &Arc<dyn Provider>,
        item: &ScheduledItem,
        parent_session_id: &str,
    ) -> anyhow::Result<String> {
        let mut child = match Session::load(parent_session_id) {
            Ok(parent) => {
                let mut child = Session::create(
                    Some(parent_session_id.to_string()),
                    Some(
                        item.task_description
                            .clone()
                            .unwrap_or_else(|| "Scheduled task".to_string()),
                    ),
                );
                child.replace_messages(parent.messages.clone());
                child.compaction = parent.compaction.clone();
                child.provider_key = parent.provider_key.clone();
                child.route_api_method = parent.route_api_method.clone();
                child.model = parent.model.clone();
                child.agent_model_overrides = parent.agent_model_overrides.clone();
                child.subagent_model = parent.subagent_model.clone();
                child.improve_mode = parent.improve_mode;
                child.autoreview_enabled = parent.autoreview_enabled;
                child.autojudge_enabled = parent.autojudge_enabled;
                child.is_canary = parent.is_canary;
                child.testing_build = parent.testing_build.clone();
                child.is_debug = parent.is_debug;
                child.memory_injections = parent.memory_injections.clone();
                child.replay_events = parent.replay_events.clone();
                child.working_dir = item.working_dir.clone().or(parent.working_dir.clone());
                child
            }
            Err(err) => {
                logging::warn(&format!(
                    "Ambient runner: failed to load parent session {} for spawned scheduled task {}; creating a fresh child instead: {}",
                    parent_session_id, item.id, err
                ));
                let mut child = Session::create(
                    Some(parent_session_id.to_string()),
                    Some(
                        item.task_description
                            .clone()
                            .unwrap_or_else(|| "Scheduled task".to_string()),
                    ),
                );
                child.working_dir = item.working_dir.clone();
                child
            }
        };
        child.status = crate::session::SessionStatus::Closed;
        child.save()?;

        let child_session_id = child.id.clone();
        let child_is_canary = child.is_canary;
        let child_is_debug = child.is_debug;
        let cycle_provider = provider.fork();
        let registry = tool::Registry::new(cycle_provider.clone()).await;
        if child_is_canary {
            registry.register_selfdev_tools().await;
        }

        let mut agent = Agent::new_with_session(cycle_provider, registry, child, None);
        agent.set_debug(child_is_debug);
        if item.working_dir.is_some() {
            agent.set_working_dir_for_pending_context(item.working_dir.clone());
        }

        let reminder = ambient::format_scheduled_session_message(item);
        let _ = agent
            .run_once_capture_with_display_role(
                &reminder,
                Some(crate::session::StoredDisplayRole::System),
            )
            .await?;
        agent.mark_closed();
        Ok(child_session_id)
    }

    async fn deliver_scheduled_direct_item(
        &self,
        provider: &Arc<dyn Provider>,
        item: &ScheduledItem,
    ) -> anyhow::Result<()> {
        match &item.target {
            ScheduleTarget::Ambient => Ok(()),
            ScheduleTarget::Session { session_id } => {
                let reminder = ambient::format_scheduled_session_message(item);
                match self.notify_live_session(session_id, &reminder).await {
                    Ok(()) => {
                        logging::info(&format!(
                            "Ambient runner: delivered scheduled task {} to live session {}",
                            item.id, session_id
                        ));
                        Ok(())
                    }
                    Err(err) => {
                        logging::info(&format!(
                            "Ambient runner: live delivery for {} fell back to headless resume: {}",
                            session_id, err
                        ));
                        self.resume_dead_session_with_reminder(provider, item, session_id)
                            .await
                    }
                }
            }
            ScheduleTarget::Spawn { parent_session_id } => {
                let spawned_session_id = self
                    .spawn_session_for_scheduled_item(provider, item, parent_session_id)
                    .await?;
                logging::info(&format!(
                    "Ambient runner: spawned scheduled task {} into child session {} from {}",
                    item.id, spawned_session_id, parent_session_id
                ));
                Ok(())
            }
        }
    }

    async fn deliver_ready_direct_items(
        &self,
        provider: &Arc<dyn Provider>,
        items: Vec<ScheduledItem>,
    ) {
        for item in items {
            if let Err(e) = self.deliver_scheduled_direct_item(provider, &item).await {
                logging::error(&format!(
                    "Ambient runner: failed to deliver scheduled direct item {}: {}",
                    item.id, e
                ));
            }
        }
    }

    /// Claims the queued direct-delivery item `id` for a supervisor
    /// `schedule_fired` and starts its delivery in the background. Removing
    /// it from the queue (under the queue lock) is the claim: a second fire,
    /// or one racing the local loop, finds nothing and is a duplicate.
    pub async fn fire_scheduled(
        &self,
        provider: Arc<dyn Provider>,
        id: &str,
    ) -> anyhow::Result<FireResult> {
        let claim_id = id.to_string();
        let claimed = tokio::task::spawn_blocking(move || claim_direct_item(&claim_id))
            .await
            .map_err(|e| anyhow::anyhow!("schedule claim task failed: {e}"))??;
        let Some(item) = claimed else {
            logging::info(&format!(
                "Ambient runner: schedule_fired for {id}: no queued direct item (duplicate)"
            ));
            return Ok(FireResult::Duplicate);
        };
        logging::info(&format!(
            "Ambient runner: schedule_fired claimed {} (due {})",
            item.id, item.scheduled_for
        ));
        let runner = self.clone();
        tokio::spawn(async move {
            if let Err(e) = runner.deliver_scheduled_direct_item(&provider, &item).await {
                logging::error(&format!(
                    "Ambient runner: failed to deliver fired schedule {}: {}",
                    item.id, e
                ));
            }
        });
        Ok(FireResult::Accepted)
    }

    /// Start the background delivery loop. Call from a tokio::spawn.
    pub async fn run_loop(self, provider: Arc<dyn Provider>) {
        {
            let mut running = self.inner.running.write().await;
            *running = true;
        }
        logging::info("Schedule runner: starting background loop");

        loop {
            // While the supervisor link is up its timers fire direct items
            // (`schedule_fired`); the loop only takes items the supervisor
            // left overdue past the fallback grace.
            let (ready_direct_items, next_direct_due) = match AmbientManager::new() {
                Ok(mut mgr) => take_local_direct_items(
                    &mut mgr,
                    crate::server::supervisor_link::schedules_fired_by_supervisor(),
                    crate::server::supervisor_link::schedules_records_only(),
                ),
                Err(e) => {
                    logging::error(&format!("Schedule runner: failed to load queue: {}", e));
                    (Vec::new(), None)
                }
            };

            if !ready_direct_items.is_empty() {
                self.deliver_ready_direct_items(&provider, ready_direct_items)
                    .await;
            }

            let sleep_secs = next_direct_due
                .map(|next| (next - Utc::now()).num_seconds().max(0) as u64)
                .map(|secs| secs.clamp(1, MAX_IDLE_POLL_SECS))
                .unwrap_or(MAX_IDLE_POLL_SECS);

            tokio::select! {
                _ = self.inner.wake_notify.notified() => {},
                _ = tokio::time::sleep(std::time::Duration::from_secs(sleep_secs)) => {},
            }
        }
    }
}

// ---------------------------------------------------------------------------

#[cfg(test)]
#[path = "runner_tests.rs"]
mod runner_tests;
