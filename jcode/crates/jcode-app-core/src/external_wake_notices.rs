//! Notices handed to an external harness through `WakeRequested`.
//!
//! In external wake mode the server does not start the turn itself: the
//! harness receives the notification and sends it back as an ordinary
//! message. Without this registry that echo is stored as a user message, so
//! swarm completion reports and await results render as if the user typed
//! them. The agent consults the registry when it stores an incoming message
//! and marks an echoed notice as a system entry. The model still receives the
//! full content.

use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

const MAX_PENDING_PER_SESSION: usize = 32;

static PENDING: LazyLock<Mutex<HashMap<String, Vec<String>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Remember a notice that was sent to an external harness for `session_id`.
pub fn record(session_id: &str, notification: &str) {
    let notice = notification.trim();
    if notice.is_empty() {
        return;
    }
    let Ok(mut pending) = PENDING.lock() else {
        return;
    };
    let list = pending.entry(session_id.to_string()).or_default();
    list.push(notice.to_string());
    if list.len() > MAX_PENDING_PER_SESSION {
        let excess = list.len() - MAX_PENDING_PER_SESSION;
        list.drain(..excess);
    }
}

/// True (and consumes the matching notices) when `content` echoes one or more
/// notices previously recorded for `session_id`.
pub fn take_echo(session_id: &str, content: &str) -> bool {
    let content = content.trim();
    if content.is_empty() {
        return false;
    }
    let Ok(mut pending) = PENDING.lock() else {
        return false;
    };
    let Some(list) = pending.get_mut(session_id) else {
        return false;
    };
    let before = list.len();
    list.retain(|notice| !content.contains(notice.as_str()));
    let matched = list.len() != before;
    if list.is_empty() {
        pending.remove(session_id);
    }
    matched
}
