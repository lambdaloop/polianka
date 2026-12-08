//! `idempotent_create`: `create_session{idempotency_key}` maps to one session
//! for 24h, persisted so it survives a bridge restart.

use super::*;

const TTL_SECS: u64 = 24 * 60 * 60;

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

impl BridgeState {
    fn idem_path() -> Option<std::path::PathBuf> {
        Some(Self::jcode_home()?.join("sdk-idempotency.json"))
    }

    fn idem_load() -> serde_json::Map<String, Value> {
        let Some(path) = Self::idem_path() else {
            return Default::default();
        };
        std::fs::read_to_string(path)
            .ok()
            .and_then(|t| serde_json::from_str::<Value>(&t).ok())
            .and_then(|v| v.as_object().cloned())
            .unwrap_or_default()
    }

    /// Session id previously created under `key` within the TTL.
    pub(super) fn idem_lookup(key: &str) -> Option<String> {
        let _guard = Self::state_write_guard();
        let entry = Self::idem_load().get(key).cloned()?;
        let at = entry["at"].as_u64()?;
        (now_secs().saturating_sub(at) < TTL_SECS)
            .then(|| entry["session_id"].as_str().map(str::to_string))
            .flatten()
    }

    pub(super) fn idem_record(key: &str, session_id: &str) {
        let _guard = Self::state_write_guard();
        let Some(path) = Self::idem_path() else {
            return;
        };
        let now = now_secs();
        let mut map = Self::idem_load();
        map.retain(|_, v| {
            v["at"]
                .as_u64()
                .is_some_and(|at| now.saturating_sub(at) < TTL_SECS)
        });
        map.insert(
            key.to_string(),
            json!({"session_id": session_id, "at": now}),
        );
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(text) = serde_json::to_string(&Value::Object(map)) {
            let _ = Self::atomic_owner_write(&path, text.as_bytes());
        }
    }
}
