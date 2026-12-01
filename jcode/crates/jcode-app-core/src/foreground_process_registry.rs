//! Process groups of foreground shell commands, keyed by session.
//!
//! Why this exists: Stop fires the turn's cancel signal, but a foreground bash
//! command only notices it when the turn task is aborted about 500 ms later.
//! Dropping that task signals only the direct `bash` child, so a `sleep` or a
//! build started by the command keeps running after the UI already shows the
//! session as idle. Killing the command's process group at Stop ends the whole
//! command within milliseconds.
//!
//! Reload shares the cancel signal with Stop, so the reload-persistable branch
//! of bash cannot tell them apart from the signal alone. Only the Stop path
//! (`SessionControlHandle::request_cancel`) calls [`kill_session`]; it also marks
//! each command as stopped, so that branch ends the command instead of moving it
//! to the background.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

static NEXT_TOKEN: AtomicU64 = AtomicU64::new(1);

struct Entry {
    session_id: String,
    pgid: u32,
    stopped: Arc<AtomicBool>,
}

/// Registration token -> entry. Keyed by token so a renamed session still
/// unregisters its commands by token on drop.
static FOREGROUND_GROUPS: LazyLock<Mutex<HashMap<u64, Entry>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// RAII registration for one foreground command. Dropping the guard removes the
/// group, so a finished, promoted or aborted command is never signalled later.
pub struct ForegroundProcessGuard {
    token: u64,
    stopped: Arc<AtomicBool>,
}

impl ForegroundProcessGuard {
    /// True once a Stop has killed this command's process group.
    pub fn stopped(&self) -> bool {
        self.stopped.load(Ordering::SeqCst)
    }
}

/// Register the process group `pgid` of a foreground command running in
/// `session_id`. The guard must live as long as the command is foreground.
pub fn register(session_id: &str, pgid: u32) -> ForegroundProcessGuard {
    let token = NEXT_TOKEN.fetch_add(1, Ordering::Relaxed);
    let stopped = Arc::new(AtomicBool::new(false));
    FOREGROUND_GROUPS
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .insert(
            token,
            Entry {
                session_id: session_id.to_string(),
                pgid,
                stopped: Arc::clone(&stopped),
            },
        );
    ForegroundProcessGuard { token, stopped }
}

impl Drop for ForegroundProcessGuard {
    fn drop(&mut self) {
        FOREGROUND_GROUPS
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .remove(&self.token);
    }
}

/// Move the registrations of a renamed session to its new id, mirroring
/// `turn_cancel_registry::rename_active_turns`: a turn that is still running
/// keeps its commands reachable by Stop after attach or resume.
pub fn rename_session(old_session_id: &str, new_session_id: &str) {
    if old_session_id == new_session_id {
        return;
    }
    let mut map = FOREGROUND_GROUPS
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    for entry in map.values_mut() {
        if entry.session_id == old_session_id {
            entry.session_id = new_session_id.to_string();
        }
    }
}

/// SIGKILL every registered foreground process group of `session_id` and mark
/// those commands as stopped. Returns how many groups were signalled. The
/// guards unregister the groups when the commands finish.
pub fn kill_session(session_id: &str) -> usize {
    let targets: Vec<(u32, Arc<AtomicBool>)> = {
        let map = FOREGROUND_GROUPS
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        map.values()
            .filter(|entry| entry.session_id == session_id)
            .map(|entry| (entry.pgid, Arc::clone(&entry.stopped)))
            .collect()
    };
    for (pgid, stopped) in &targets {
        stopped.store(true, Ordering::SeqCst);
        #[cfg(unix)]
        let signal = libc::SIGKILL;
        #[cfg(not(unix))]
        let signal = 9;
        if let Err(error) = crate::platform::signal_detached_process_group(*pgid, signal) {
            crate::logging::info(&format!(
                "FOREGROUND_KILL_FAILED session={} pgid={} error={}",
                session_id, pgid, error
            ));
        }
    }
    if !targets.is_empty() {
        crate::logging::info(&format!(
            "FOREGROUND_GROUPS_KILLED session={} groups={}",
            session_id,
            targets.len()
        ));
    }
    targets.len()
}

/// Number of foreground command groups registered for `session_id`.
pub fn registered_count(session_id: &str) -> usize {
    FOREGROUND_GROUPS
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .values()
        .filter(|entry| entry.session_id == session_id)
        .count()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guard_survives_rename_and_unregisters_by_token() {
        let guard = register("fg-test-a", 900_000_001);
        assert_eq!(registered_count("fg-test-a"), 1);
        rename_session("fg-test-a", "fg-test-b");
        assert_eq!(registered_count("fg-test-a"), 0);
        assert_eq!(registered_count("fg-test-b"), 1);
        drop(guard);
        assert_eq!(registered_count("fg-test-b"), 0);
    }

    #[test]
    fn kill_session_marks_only_its_own_groups_stopped() {
        // Pids above the kernel pid_max (4194304): no live group can match, so
        // the kill returns ESRCH and must not panic or touch other sessions.
        let a = register("fg-test-kill", 900_000_002);
        let b = register("fg-test-other", 900_000_003);
        assert!(!a.stopped());
        assert_eq!(kill_session("fg-test-kill"), 1);
        assert!(a.stopped());
        assert!(!b.stopped());
        assert_eq!(kill_session("fg-test-missing"), 0);
        assert_eq!(registered_count("fg-test-other"), 1);
    }
}
