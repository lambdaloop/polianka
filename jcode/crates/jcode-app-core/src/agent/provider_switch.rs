//! Model and reasoning-effort switches that arrive while a turn owns the Agent.
//!
//! A running turn holds the Agent mutex, so a `set_model` / `set_reasoning_effort`
//! request cannot mutate the Agent until the turn ends. Instead the server parks
//! the request in this lock-free queue and the turn loop drains it before it
//! builds the next provider request: the switch takes effect at the next safe
//! point (between tool results and the next API call), like a steer.
//!
//! Every request keeps its own id and client channel, so the `ModelChanged` /
//! `ReasoningEffortChanged` confirmation is sent when the switch really applied.

use super::Agent;
use crate::protocol::ServerEvent;
use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex as StdMutex};
use tokio::sync::mpsc;

#[derive(Debug, Clone)]
pub enum ProviderSwitchKind {
    Model(String),
    ReasoningEffort(String),
}

pub struct PendingProviderSwitch {
    pub id: u64,
    pub kind: ProviderSwitchKind,
    pub client_event_tx: mpsc::UnboundedSender<ServerEvent>,
}

/// Shared between the Agent (which drains it) and the server (which fills it
/// without taking the Agent lock).
#[derive(Clone, Default)]
pub struct ProviderSwitchQueue(Arc<StdMutex<Vec<PendingProviderSwitch>>>);

impl ProviderSwitchQueue {
    pub fn push(&self, switch: PendingProviderSwitch) {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(switch);
    }

    pub fn take_all(&self) -> Vec<PendingProviderSwitch> {
        std::mem::take(
            &mut *self
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        )
    }

    pub fn len(&self) -> usize {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

static SESSION_SWITCH_QUEUES: LazyLock<StdMutex<HashMap<String, ProviderSwitchQueue>>> =
    LazyLock::new(|| StdMutex::new(HashMap::new()));

/// Register (or replace) the queue a session's turn loop drains.
pub fn register_provider_switch_queue(session_id: &str, queue: ProviderSwitchQueue) {
    if let Ok(mut map) = SESSION_SWITCH_QUEUES.lock() {
        map.insert(session_id.to_string(), queue);
    }
}

pub fn provider_switch_queue_for_session(session_id: &str) -> Option<ProviderSwitchQueue> {
    SESSION_SWITCH_QUEUES
        .lock()
        .ok()
        .and_then(|map| map.get(session_id).cloned())
}

pub fn rename_provider_switch_queue(old_session_id: &str, new_session_id: &str) {
    if let Ok(mut map) = SESSION_SWITCH_QUEUES.lock()
        && let Some(queue) = map.remove(old_session_id)
    {
        map.insert(new_session_id.to_string(), queue);
    }
}

pub fn remove_provider_switch_queue(session_id: &str) {
    if let Ok(mut map) = SESSION_SWITCH_QUEUES.lock() {
        map.remove(session_id);
    }
}

impl Agent {
    /// A mid-turn model switch can change the reasoning wire format: never send
    /// another provider's signed thinking or encrypted reasoning items.
    pub(super) fn drop_foreign_replay_blocks(&self, messages: &mut [crate::message::Message]) {
        let foreign =
            crate::message::drop_foreign_replay_blocks(messages, self.provider.reasoning_replay());
        if foreign > 0 {
            crate::logging::info(&format!(
                "Dropped {foreign} replay block(s) the active provider cannot accept"
            ));
        }
    }

    /// Lock-free handle the server uses to park a switch while a turn runs.
    pub fn provider_switch_queue(&self) -> ProviderSwitchQueue {
        self.provider_switches.clone()
    }

    /// Apply every parked switch, in arrival order. Called at the head of the
    /// turn loop (before the next provider request is built) and when the
    /// Agent lock is next free, whichever comes first. Returns how many applied.
    pub(crate) fn apply_pending_provider_switches(&mut self) -> usize {
        let pending = self.provider_switches.take_all();
        let count = pending.len();
        for switch in pending {
            match switch.kind {
                ProviderSwitchKind::Model(model) => {
                    crate::server::apply_set_model(switch.id, model, self, &switch.client_event_tx);
                }
                ProviderSwitchKind::ReasoningEffort(effort) => {
                    crate::server::apply_set_reasoning_effort(
                        switch.id,
                        effort,
                        self,
                        &switch.client_event_tx,
                    );
                }
            }
        }
        count
    }
}
