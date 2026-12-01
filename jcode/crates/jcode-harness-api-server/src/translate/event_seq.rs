//! `event_seq`: per-session monotonic event sequence numbers, a bounded replay
//! ring, and `attach{resume_after}`.
//!
//! The high-water mark is persisted in blocks so numbers never repeat across a
//! bridge restart. The ring is in memory: after a restart a resuming client
//! gets `resync_required` instead of a replay.

use super::*;
use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;

/// Frames kept per session for replay.
pub const RING_CAPACITY: usize = 2000;
/// Sequence numbers reserved on disk per write.
const RESERVE_BLOCK: u64 = 1000;

#[derive(Default)]
struct Ring {
    /// Highest seq handed out.
    latest: u64,
    /// Highest seq reserved on disk.
    reserved: u64,
    frames: VecDeque<(u64, Value)>,
}

static RINGS: Mutex<Option<HashMap<String, Ring>>> = Mutex::new(None);

/// Result of resuming from a sequence number.
#[derive(Debug, PartialEq)]
pub enum Resume {
    Replay(Vec<Value>),
    Resync { latest_seq: u64 },
}

impl BridgeState {
    fn seq_path() -> Option<std::path::PathBuf> {
        Some(Self::jcode_home()?.join("sdk-event-seq.json"))
    }

    fn seq_load() -> serde_json::Map<String, Value> {
        Self::seq_path()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|t| serde_json::from_str::<Value>(&t).ok())
            .and_then(|v| v.as_object().cloned())
            .unwrap_or_default()
    }

    fn seq_reserve(session: &str, upto: u64) {
        let _guard = Self::state_write_guard();
        let Some(path) = Self::seq_path() else {
            return;
        };
        let mut map = Self::seq_load();
        map.insert(session.to_string(), Value::from(upto));
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(text) = serde_json::to_string(&Value::Object(map)) {
            let _ = Self::atomic_owner_write(&path, text.as_bytes());
        }
    }

    fn with_ring<T>(session: &str, f: impl FnOnce(&mut Ring) -> T) -> T {
        let mut guard = RINGS.lock().unwrap_or_else(|e| e.into_inner());
        let rings = guard.get_or_insert_with(HashMap::new);
        if !rings.contains_key(session) {
            let reserved = Self::seq_load()
                .get(session)
                .and_then(Value::as_u64)
                .unwrap_or(0);
            // Anything up to the reservation may have been issued before a
            // restart, so numbering resumes above it.
            rings.insert(
                session.to_string(),
                Ring {
                    latest: reserved,
                    reserved,
                    frames: VecDeque::new(),
                },
            );
        }
        f(rings.get_mut(session).expect("ring inserted"))
    }

    /// Serialize a streamed frame, adding `seq` and recording it for replay.
    /// Replies and frames before a session is known pass through unnumbered.
    pub fn seq_stamp(&self, frame: &ServerFrame) -> Value {
        let mut value = serde_json::to_value(frame).unwrap_or(Value::Null);
        let Some(session) = self.session_id.as_deref() else {
            return value;
        };
        if !self.event_seq || frame.reply_to.is_some() || !value.is_object() {
            return value;
        }
        let (seq, reserve) = Self::with_ring(session, |ring| {
            ring.latest += 1;
            let reserve = ring.latest > ring.reserved;
            if reserve {
                ring.reserved = ring.latest + RESERVE_BLOCK;
            }
            (ring.latest, reserve.then_some(ring.reserved))
        });
        value["seq"] = Value::from(seq);
        if let Some(upto) = reserve {
            Self::seq_reserve(session, upto);
        }
        Self::with_ring(session, |ring| {
            ring.frames.push_back((seq, value.clone()));
            while ring.frames.len() > RING_CAPACITY {
                ring.frames.pop_front();
            }
        });
        value
    }

    /// What a client that last saw `after` is owed.
    pub fn seq_resume(session: &str, after: u64) -> Resume {
        Self::with_ring(session, |ring| {
            if after >= ring.latest {
                return Resume::Replay(Vec::new());
            }
            match ring.frames.front() {
                Some((first, _)) if *first <= after + 1 => Resume::Replay(
                    ring.frames
                        .iter()
                        .filter(|(seq, _)| *seq > after)
                        .map(|(_, v)| v.clone())
                        .collect(),
                ),
                _ => Resume::Resync {
                    latest_seq: ring.latest,
                },
            }
        })
    }

    /// Frames owed to an `attach{resume_after}`, once the session is known.
    pub fn take_resume_replay(&mut self) -> Vec<Value> {
        let (Some(after), Some(session)) = (self.resume_after, self.session_id.clone()) else {
            return Vec::new();
        };
        self.resume_after = None;
        match Self::seq_resume(&session, after) {
            Resume::Replay(frames) => frames,
            Resume::Resync { latest_seq } => vec![
                serde_json::to_value(ServerFrame::event(ApiEvent::ResyncRequired {
                    session_id: session,
                    latest_seq,
                }))
                .unwrap_or(Value::Null),
            ],
        }
    }
}

#[cfg(test)]
pub(super) fn forget_ring_for_test(session: &str) {
    if let Some(rings) = RINGS.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
        rings.remove(session);
    }
}
