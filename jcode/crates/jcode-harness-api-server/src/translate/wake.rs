//! `wake_ack`: host-owned wake requests with an acknowledgement deadline.

use super::*;
use std::time::{Duration, Instant};

/// Default time a host has to acknowledge a wake request.
pub const DEFAULT_WAKE_ACK_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone)]
pub(super) struct PendingWake {
    pub(super) wake_id: String,
    pub(super) deadline: Instant,
    pub(super) notification: String,
}

/// An expired wake: the bridge wakes the session itself.
#[derive(Debug, Clone)]
pub struct WakeFallback {
    pub wake_id: String,
    pub notification: String,
}

impl BridgeState {
    pub fn enable_wake_ack(&mut self, timeout: Option<Duration>) {
        self.wake_ack = true;
        self.wake_timeout = timeout.unwrap_or(DEFAULT_WAKE_ACK_TIMEOUT);
    }

    /// Mint a wake id and start its deadline. Only used with the cap granted.
    pub(super) fn wake_track(&mut self, notification: &str) -> String {
        self.wake_seq += 1;
        let wake_id = format!("wake-{}-{}", self.wake_epoch(), self.wake_seq);
        self.wakes.push(PendingWake {
            wake_id: wake_id.clone(),
            deadline: Instant::now() + self.wake_timeout,
            notification: notification.to_string(),
        });
        wake_id
    }

    fn wake_epoch(&self) -> String {
        let ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        crate::v2::base36(ms)
    }

    /// Host acknowledged a wake. Late or unknown ids are a no-op.
    pub(super) fn wake_ack_received(&mut self, wake_id: &str) {
        self.wakes.retain(|w| w.wake_id != wake_id);
    }

    /// Earliest pending deadline, if any.
    pub fn next_wake_deadline(&self) -> Option<Instant> {
        self.wakes.iter().map(|w| w.deadline).min()
    }

    /// Remove and return wakes whose deadline has passed.
    pub fn take_expired_wakes(&mut self, now: Instant) -> Vec<WakeFallback> {
        let mut expired = Vec::new();
        self.wakes.retain(|w| {
            if w.deadline <= now {
                expired.push(WakeFallback {
                    wake_id: w.wake_id.clone(),
                    notification: w.notification.clone(),
                });
                false
            } else {
                true
            }
        });
        expired
    }

    /// The legacy request that makes this connection the session's wake owner,
    /// emitted once the session id is known.
    pub fn take_wake_owner_request(&mut self) -> Option<Value> {
        if !self.wake_ack || self.wake_owner_sent || self.session_id.is_none() {
            return None;
        }
        self.wake_owner_sent = true;
        let id = self.legacy_id();
        Some(json!({"type": "set_wake_owner", "id": id, "host": true}))
    }

    /// Frames and legacy requests for one expired wake.
    pub fn wake_fallback_outbound(&mut self, fallback: &WakeFallback) -> (ServerFrame, Value) {
        let id = self.legacy_id();
        (
            ServerFrame::event(ApiEvent::WakeFallback {
                session_id: self.session_id.clone().unwrap_or_default(),
                wake_id: fallback.wake_id.clone(),
            }),
            json!({"type": "message", "id": id, "content": fallback.notification}),
        )
    }
}
