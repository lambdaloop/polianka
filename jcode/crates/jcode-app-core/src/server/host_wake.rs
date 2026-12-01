//! Sessions whose wake decisions are owned by an attached host client.
//!
//! A host registers through the harness `wake_owner:"host"` hello option. The
//! daemon then emits `WakeRequested` for that session even in internal wake
//! mode, and the host (or its bridge) answers or falls back.

use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

static HOSTS: LazyLock<Mutex<HashMap<String, String>>> = LazyLock::new(Default::default);

/// Register `connection` as the wake owner of `session`.
pub(super) fn set(session: &str, connection: &str) {
    HOSTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(session.into(), connection.into());
}

/// Drop every registration made by `connection`.
pub(super) fn clear_connection(connection: &str) {
    HOSTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|_, owner| owner != connection);
}

pub(super) fn is_host(session: &str) -> bool {
    HOSTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .contains_key(session)
}

/// Removes the connection's registrations when it ends.
pub(super) struct HostWakeGuard(pub String);

impl Drop for HostWakeGuard {
    fn drop(&mut self) {
        clear_connection(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registration_lasts_until_the_connection_ends() {
        set("host-wake-a", "conn-1");
        assert!(is_host("host-wake-a"));
        assert!(!is_host("host-wake-b"));
        drop(HostWakeGuard("conn-1".into()));
        assert!(!is_host("host-wake-a"));
    }
}
