//! Append-only per-turn context telemetry.
//!
//! One JSON object per provider request, written to
//! `<durable_state_dir>/session-telemetry/<session_id>.jsonl` beside the
//! read-only resume preview snapshot (`session_context_snapshot.rs`). Rows are
//! numbers and short labels only: no prompts, no credentials, no message text.
//!
//! The file is a sidecar on purpose. It must stay out of the session journal
//! (the journal is replayed and re-saved on every turn, and the picker parses
//! it), so a diagnostic row can never grow a session file or break a load.

use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};

/// One provider request's context accounting.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ContextTelemetryRow {
    pub session: String,
    pub turn: u64,
    pub call: u32,
    /// Manager context revision the row was measured at.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Declared usage accounting: `split` or `inclusive`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accounting: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub observed_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub calibration: Option<f32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub budget: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folded_chars_saved: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_folds: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub saved_this_turn: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_read: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub missed_tokens: Option<u64>,
    /// KV-cache miss reason label, e.g. `harness:_prefix_changed`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub miss_reason: Option<String>,
    /// Whether the cached message prefix changed since the previous request.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prefix_changed: Option<bool>,
    /// Kind of fold that landed since the previous request, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fold_kind: Option<String>,
    /// Sweep gate answer for the request assembly that produced this row:
    /// `fold_now`, `defer` or `consolidate_now` (plan 5.1).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gate: Option<String>,
    /// Short gate reason label, e.g. `within_budget`, `cooldown`,
    /// `hard_overflow`. Never message text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// Projected prompt tokens the gate compared against the ceiling.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub projected: Option<u64>,
    /// Usable window the gate measured the projection against.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usable_window: Option<u64>,
    /// Ranges a `fold_now` decision named.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ranges: Option<u32>,
    /// Whether the gate answered because the prompt overflowed the hard ceiling.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub overflow: Option<bool>,
}

/// Whether a session id is safe to embed in a telemetry file name.
fn valid_session_id(session_id: &str) -> bool {
    !session_id.is_empty()
        && session_id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
}

/// `<durable_state_dir>/session-telemetry/<session_id>.jsonl`.
pub fn telemetry_row_path(session_id: &str) -> Option<PathBuf> {
    if !valid_session_id(session_id) {
        return None;
    }
    Some(
        crate::storage::durable_state_dir()
            // Same directory the read-only preview snapshot uses.
            .join("session-telemetry")
            .join(format!("{session_id}.jsonl")),
    )
}

static LOGGED_WRITE_FAILURE: AtomicBool = AtomicBool::new(false);

/// Rotate a sidecar once it grows past this size (plan 9.6).
pub const TELEMETRY_MAX_BYTES: u64 = 50 * 1024 * 1024;
/// Rotate a sidecar that has not been written for this many days (plan 9.6).
pub const TELEMETRY_MAX_AGE: std::time::Duration = std::time::Duration::from_secs(30 * 24 * 60 * 60);

/// Move an oversized or stale sidecar to `<name>.1`, replacing the previous
/// rotation. Best-effort: errors leave the file in place.
fn rotate_telemetry_file_if_needed(path: &std::path::Path, max_bytes: u64, max_age: std::time::Duration) {
    let Ok(metadata) = std::fs::metadata(path) else {
        return;
    };
    let too_big = metadata.len() >= max_bytes;
    let too_old = metadata
        .modified()
        .ok()
        .and_then(|modified| modified.elapsed().ok())
        .is_some_and(|age| age >= max_age);
    if !too_big && !too_old {
        return;
    }
    let mut rotated = path.as_os_str().to_os_string();
    rotated.push(".1");
    let _ = std::fs::rename(path, PathBuf::from(rotated));
}

/// Append one row best-effort. Write failures are logged once and never fatal.
pub fn append_context_telemetry_row(row: &ContextTelemetryRow) {
    let Some(path) = telemetry_row_path(&row.session) else {
        return;
    };
    let Ok(mut line) = serde_json::to_string(row) else {
        return;
    };
    line.push('\n');
    rotate_telemetry_file_if_needed(&path, TELEMETRY_MAX_BYTES, TELEMETRY_MAX_AGE);
    let result = (|| -> std::io::Result<()> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)?;
        file.write_all(line.as_bytes())
    })();
    if let Err(error) = result {
        if !LOGGED_WRITE_FAILURE.swap(true, Ordering::Relaxed) {
            crate::logging::warn(&format!(
                "Could not append context telemetry row: {error}"
            ));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct HomeGuard(Option<std::ffi::OsString>);
    impl Drop for HomeGuard {
        fn drop(&mut self) {
            if let Some(home) = &self.0 {
                crate::env::set_var("JCODE_HOME", home);
            } else {
                crate::env::remove_var("JCODE_HOME");
            }
        }
    }

    #[test]
    fn telemetry_rows_append_one_json_object_per_line() {
        let _lock = crate::storage::lock_test_env();
        let _home = HomeGuard(std::env::var_os("JCODE_HOME"));
        let directory = tempfile::tempdir().unwrap();
        crate::env::set_var("JCODE_HOME", directory.path());

        let mut row = ContextTelemetryRow {
            session: "session_test_telemetry".to_string(),
            turn: 3,
            call: 2,
            revision: Some(7),
            provider: Some("anthropic".to_string()),
            model: Some("claude-test".to_string()),
            accounting: Some("split".to_string()),
            observed_tokens: Some(120_000),
            estimated_tokens: Some(118_000),
            calibration: Some(1.02),
            limit: Some(200_000),
            ..Default::default()
        };
        append_context_telemetry_row(&row);
        row.turn = 4;
        row.missed_tokens = Some(12_000);
        row.miss_reason = Some("harness:_prefix_changed".to_string());
        append_context_telemetry_row(&row);

        let path = telemetry_row_path(&row.session).expect("valid path");
        let text = std::fs::read_to_string(path).unwrap();
        let rows: Vec<ContextTelemetryRow> = text
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].turn, 3);
        assert_eq!(rows[1].turn, 4);
        assert_eq!(rows[1].missed_tokens, Some(12_000));
        assert_eq!(rows[0].observed_tokens, Some(120_000));
    }

    #[test]
    fn telemetry_rejects_path_like_session_ids() {
        assert!(telemetry_row_path("").is_none());
        assert!(telemetry_row_path("../escape").is_none());
        assert!(telemetry_row_path("has/slash").is_none());
        assert!(telemetry_row_path("session_ok-1").is_some());
    }

    #[test]
    fn telemetry_sidecar_rotates_when_oversized() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("s.jsonl");
        std::fs::write(&path, "{\"turn\":1}\n").unwrap();
        rotate_telemetry_file_if_needed(&path, 4, std::time::Duration::from_secs(60 * 60));
        assert!(!path.exists(), "oversized sidecar moved aside");
        let mut rotated = path.as_os_str().to_os_string();
        rotated.push(".1");
        assert!(std::fs::metadata(std::path::PathBuf::from(rotated)).is_ok());
        // A fresh sidecar under the limit is left alone.
        std::fs::write(&path, "x").unwrap();
        rotate_telemetry_file_if_needed(&path, 1024, std::time::Duration::from_secs(60 * 60));
        assert!(path.exists());
    }

    #[test]
    fn telemetry_sidecar_replay_is_idempotent_and_numbers_only() {
        let row = ContextTelemetryRow {
            session: "session_replay".to_string(),
            turn: 1,
            call: 1,
            observed_tokens: Some(1000),
            estimated_tokens: Some(900),
            miss_reason: Some("harness:_prefix_changed".to_string()),
            fold_kind: Some("model_driven".to_string()),
            ..Default::default()
        };
        let line = serde_json::to_string(&row).unwrap();
        let parsed: ContextTelemetryRow = serde_json::from_str(&line).unwrap();
        assert_eq!(parsed, row);
        // Parsing the same line twice yields the same row (idempotent replay).
        let again: ContextTelemetryRow = serde_json::from_str(&line).unwrap();
        assert_eq!(parsed, again);
        // The row carries no message text or tool-argument payloads.
        let value: serde_json::Value = serde_json::from_str(&line).unwrap();
        let object = value.as_object().unwrap();
        for key in ["text", "content", "prompt", "arguments", "messages", "tool_input"] {
            assert!(!object.contains_key(key), "unexpected payload key {key}");
        }
        for value in object.values() {
            if let Some(text) = value.as_str() {
                assert!(
                    !text.contains(' ') || text.len() < 64,
                    "telemetry string values are short labels: {text}"
                );
            }
        }
    }
}
