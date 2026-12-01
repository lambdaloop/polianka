//! Jcode Cloud idle-poweroff guard.
//!
//! A managed Jcode Cloud host powers off after a stretch without an SSH
//! client unless a busy marker is fresh. Turns keep running after the client
//! disconnects, so the daemon touches the marker while a session is mid-turn.

use std::path::{Path, PathBuf};

/// True on a managed Jcode Cloud machine.
pub fn is_cloud_machine() -> bool {
    std::env::var_os("JCODE_CLOUD_ENV_SESSION").is_some()
        || std::env::var_os("JCODE_CLOUD_MACHINE").is_some()
        || std::env::var("JCODE_SERVER_NAME").as_deref() == Ok("jcode-cloud")
        || Path::new("/opt/jcode-cloud/ready").exists()
}

/// Keep the cloud host's idle-poweroff guard from stopping the VM while a
/// daemon session is mid-turn without an SSH client attached. The host's
/// `idle.sh` treats a marker touched within 5 minutes as busy. Only touches,
/// never removes: staleness releases it.
pub fn touch_cloud_activity_marker() {
    if !is_cloud_machine() {
        return;
    }
    if let Some(path) = busy_marker()
        && let Err(error) = std::fs::write(&path, b"")
    {
        crate::logging::warn(&format!("cloud activity marker update failed: {error}"));
    }
}

/// The host's `idle.sh` checks this exact file name, so it keeps its
/// historical name.
fn busy_marker() -> Option<PathBuf> {
    match crate::storage::jcode_dir() {
        Ok(directory) => Some(directory.join("mobile-runner-busy")),
        Err(error) => {
            crate::logging::warn(&format!("cloud busy marker unavailable: {error:#}"));
            None
        }
    }
}
