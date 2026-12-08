//! `msg_ids`: per-message acceptance, dedupe and exactly-one injected/discarded.

use super::*;
use std::collections::BTreeMap;

const TTL_SECS: u64 = 24 * 60 * 60;
const MAX_IDS: usize = 1000;

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum MsgKind {
    Turn,
    Steer,
}

/// Correlation of an in-flight legacy request id to a client message id.
#[derive(Debug, Default)]
pub(crate) struct MsgTable {
    /// legacy request id -> (client_msg_id, kind), until the daemon acks.
    awaiting_ack: BTreeMap<u64, (String, MsgKind)>,
    /// Accepted ids not yet injected or discarded.
    open: Vec<String>,
}

impl BridgeState {
    fn msg_path() -> Option<std::path::PathBuf> {
        Some(Self::jcode_home()?.join("sdk-msg-ids.json"))
    }

    fn msg_load() -> serde_json::Map<String, Value> {
        let Some(path) = Self::msg_path() else {
            return Default::default();
        };
        std::fs::read_to_string(path)
            .ok()
            .and_then(|t| serde_json::from_str::<Value>(&t).ok())
            .and_then(|v| v.as_object().cloned())
            .unwrap_or_default()
    }

    fn msg_mutate(session: &str, f: impl FnOnce(&mut Vec<(String, u64)>, &mut Vec<String>)) {
        let _guard = Self::state_write_guard();
        let Some(path) = Self::msg_path() else {
            return;
        };
        let now = now_secs();
        let mut all = Self::msg_load();
        let entry = all.entry(session.to_string()).or_insert_with(|| json!({}));
        let mut seen: Vec<(String, u64)> = entry["seen"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|p| Some((p[0].as_str()?.to_string(), p[1].as_u64()?)))
                    .filter(|(_, at)| now.saturating_sub(*at) < TTL_SECS)
                    .collect()
            })
            .unwrap_or_default();
        let mut open: Vec<String> = entry["open"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default();
        f(&mut seen, &mut open);
        while seen.len() > MAX_IDS {
            seen.remove(0);
        }
        *entry = json!({"seen": seen, "open": open});
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(text) = serde_json::to_string(&Value::Object(all)) {
            let _ = Self::atomic_owner_write(&path, text.as_bytes());
        }
    }

    pub(super) fn msg_seen(session: &str, id: &str) -> bool {
        let _guard = Self::state_write_guard();
        let now = now_secs();
        Self::msg_load()
            .get(session)
            .and_then(|e| e["seen"].as_array())
            .is_some_and(|a| {
                a.iter().any(|p| {
                    p[0].as_str() == Some(id)
                        && p[1]
                            .as_u64()
                            .is_some_and(|at| now.saturating_sub(at) < TTL_SECS)
                })
            })
    }

    /// Frame for a duplicate send: accepted with `duplicate:true`, nothing re-sent.
    pub(super) fn msg_duplicate_frame(&self, id: &str) -> ServerFrame {
        ServerFrame::event(ApiEvent::MessageAccepted {
            session_id: self.session_id.clone().unwrap_or_default(),
            client_msg_id: Some(id.to_string()),
            disposition: Some("turn".into()),
            duplicate: Some(true),
        })
    }

    pub(super) fn msg_register(&mut self, legacy_id: u64, client_msg_id: &str, kind: MsgKind) {
        self.msgs
            .awaiting_ack
            .insert(legacy_id, (client_msg_id.to_string(), kind));
    }

    /// The daemon acked `legacy_id`: emit accepted (+ injected for plain turns).
    pub(super) fn msg_on_ack(&mut self, legacy_id: u64) -> Vec<ServerFrame> {
        let Some((id, kind)) = self.msgs.awaiting_ack.remove(&legacy_id) else {
            return vec![];
        };
        let session = self.session_id.clone().unwrap_or_default();
        let idle = !self.observed_turn_active;
        let disposition = match kind {
            MsgKind::Turn if idle => "turn",
            MsgKind::Turn => "follow_up",
            MsgKind::Steer => "steer",
        };
        let sid = session.clone();
        let cid = id.clone();
        Self::msg_mutate(&sid, |seen, open| {
            seen.push((cid.clone(), now_secs()));
            if kind == MsgKind::Steer || !idle {
                open.push(cid);
            }
        });
        let mut frames = vec![ServerFrame::event(ApiEvent::MessageAccepted {
            session_id: session.clone(),
            client_msg_id: Some(id.clone()),
            disposition: Some(disposition.into()),
            duplicate: None,
        })];
        if kind == MsgKind::Turn && idle {
            frames.push(ServerFrame::event(ApiEvent::MessageInjected {
                session_id: session,
                client_msg_id: id,
                turn_id: None,
            }));
        } else {
            self.msgs.open.push(id);
        }
        frames
    }

    /// Daemon reported an injection covering these client ids.
    pub(super) fn msg_on_injected(&mut self, ids: &[String]) -> Vec<ServerFrame> {
        let mut frames = Vec::new();
        for id in ids {
            if let Some(pos) = self.msgs.open.iter().position(|o| o == id) {
                self.msgs.open.remove(pos);
                self.msg_resolve_persisted(id);
                frames.push(ServerFrame::event(ApiEvent::MessageInjected {
                    session_id: self.session_id.clone().unwrap_or_default(),
                    client_msg_id: id.clone(),
                    turn_id: None,
                }));
            }
        }
        frames
    }

    /// Discard every open message (cancel, clear, session close).
    pub(super) fn msg_discard_all(&mut self, reason: &str) -> Vec<ServerFrame> {
        let ids = std::mem::take(&mut self.msgs.open);
        ids.into_iter()
            .map(|id| {
                self.msg_resolve_persisted(&id);
                ServerFrame::event(ApiEvent::MessageDiscarded {
                    session_id: self.session_id.clone().unwrap_or_default(),
                    client_msg_id: id,
                    reason: reason.into(),
                })
            })
            .collect()
    }

    pub(super) fn msg_discard_ids(&mut self, ids: &[String], reason: &str) -> Vec<ServerFrame> {
        let hit: Vec<String> = ids
            .iter()
            .filter(|id| self.msgs.open.contains(id))
            .cloned()
            .collect();
        self.msgs.open.retain(|o| !hit.contains(o));
        hit.into_iter()
            .map(|id| {
                self.msg_resolve_persisted(&id);
                ServerFrame::event(ApiEvent::MessageDiscarded {
                    session_id: self.session_id.clone().unwrap_or_default(),
                    client_msg_id: id,
                    reason: reason.into(),
                })
            })
            .collect()
    }

    fn msg_resolve_persisted(&self, id: &str) {
        if let Some(session) = self.session_id.as_deref() {
            Self::msg_mutate(session, |_, open| open.retain(|o| o != id));
        }
    }

    /// After attach: ids left open by a previous bridge process can never be
    /// injected, so close them out exactly once.
    pub(super) fn msg_close_stale(&mut self, session: &str) -> Vec<ServerFrame> {
        let mut stale = Vec::new();
        Self::msg_mutate(session, |_, open| {
            stale = std::mem::take(open);
        });
        stale
            .into_iter()
            .filter(|id| !self.msgs.open.contains(id))
            .map(|id| {
                ServerFrame::event(ApiEvent::MessageDiscarded {
                    session_id: session.to_string(),
                    client_msg_id: id,
                    reason: "session_closed".into(),
                })
            })
            .collect()
    }
}
