//! Route feedback for upstreams that silently drop requested reasoning.
//!
//! OpenRouter-style exchanges (Architect Inference among them) can hand a
//! request to an upstream that accepts `reasoning_effort` but streams a final
//! answer with no reasoning at all. That leaves tool-call turns without any
//! chain of thought to replay, which makes long tool loops lose the model's
//! plan. When a stream finishes successfully without any reasoning even though
//! the request asked for it, record the upstream provider for this endpoint and
//! model, and exclude it from subsequent requests until the entry expires.

use serde_json::Value;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

/// How long an upstream stays excluded after dropping requested reasoning.
pub const REASONING_DROP_TTL_SECS: u64 = 15 * 60;

static REASONING_DROPS: LazyLock<Mutex<HashMap<String, HashMap<String, StoredDrop>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[derive(Clone)]
struct StoredDrop {
    provider: String,
    recorded_at: Instant,
}

fn feedback_key(api_base: &str, model: &str) -> String {
    format!(
        "{}\n{}",
        api_base.trim().trim_end_matches('/').to_ascii_lowercase(),
        model.trim().to_ascii_lowercase()
    )
}

fn prune_expired(entries: &mut HashMap<String, StoredDrop>, now: Instant) {
    entries.retain(|_, entry| {
        now.duration_since(entry.recorded_at) < Duration::from_secs(REASONING_DROP_TTL_SECS)
    });
}

/// Whether a request body explicitly asks the upstream for reasoning output.
pub fn request_expects_reasoning(request: &Value) -> bool {
    let effort_requested = request
        .get("reasoning_effort")
        .and_then(Value::as_str)
        .is_some_and(|effort| {
            let effort = effort.trim();
            !effort.is_empty() && !effort.eq_ignore_ascii_case("none")
        });
    let unified_reasoning_requested =
        request
            .get("reasoning")
            .is_some_and(|reasoning| match reasoning {
                Value::String(effort) => {
                    let effort = effort.trim();
                    !effort.is_empty() && !effort.eq_ignore_ascii_case("none")
                }
                Value::Object(_) => true,
                _ => false,
            });
    let thinking_enabled = request
        .get("thinking")
        .and_then(|thinking| thinking.get("type"))
        .and_then(Value::as_str)
        == Some("enabled");
    effort_requested || unified_reasoning_requested || thinking_enabled
}

/// Record that `provider` finished a reasoning request without any reasoning.
/// Returns true when this is a new or refreshed exclusion worth logging.
pub fn record_reasoning_drop(api_base: &str, model: &str, provider: &str) -> bool {
    let provider = provider.trim();
    if provider.is_empty() {
        return false;
    }
    let key = feedback_key(api_base, model);
    let provider_key = provider.to_ascii_lowercase();
    let now = Instant::now();
    let mut guard = REASONING_DROPS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let entries = guard.entry(key).or_default();
    prune_expired(entries, now);
    if let Some(existing) = entries.get_mut(&provider_key) {
        existing.recorded_at = now;
        return false;
    }
    entries.insert(
        provider_key,
        StoredDrop {
            provider: provider.to_string(),
            recorded_at: now,
        },
    );
    true
}

/// Providers currently excluded for this endpoint and model, in insertion order.
pub fn excluded_providers(api_base: &str, model: &str) -> Vec<String> {
    let key = feedback_key(api_base, model);
    let now = Instant::now();
    let mut guard = REASONING_DROPS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let Some(entries) = guard.get_mut(&key) else {
        return Vec::new();
    };
    prune_expired(entries, now);
    if entries.is_empty() {
        guard.remove(&key);
        return Vec::new();
    }
    entries
        .values()
        .map(|entry| entry.provider.clone())
        .collect()
}

/// Forget all recorded reasoning-drop exclusions for an endpoint and model.
///
/// Used when the exclusions themselves made a request impossible to route, so
/// the next attempt can fall back to the full eligible market instead of
/// refusing every offer.
pub fn clear_reasoning_drops(api_base: &str, model: &str) {
    let key = feedback_key(api_base, model);
    let mut guard = REASONING_DROPS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    guard.remove(&key);
}

/// Clear all recorded exclusions. Only used by tests.
#[doc(hidden)]
pub fn clear_reasoning_drops_for_tests() {
    REASONING_DROPS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clear();
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn request_expects_reasoning_detects_reasoning_controls() {
        assert!(request_expects_reasoning(
            &json!({"reasoning_effort": "high"})
        ));
        assert!(request_expects_reasoning(
            &json!({"reasoning": {"effort": "medium"}})
        ));
        assert!(request_expects_reasoning(&json!({"reasoning": "high"})));
        assert!(request_expects_reasoning(
            &json!({"thinking": {"type": "enabled"}})
        ));
        assert!(!request_expects_reasoning(&json!({})));
        assert!(!request_expects_reasoning(
            &json!({"reasoning_effort": "none"})
        ));
        assert!(!request_expects_reasoning(
            &json!({"thinking": {"type": "disabled"}})
        ));
    }

    #[test]
    fn reasoning_drop_feedback_is_scoped_to_endpoint_and_model() {
        clear_reasoning_drops_for_tests();
        assert!(record_reasoning_drop(
            "https://router.example/v1/",
            "deepseek-test-model",
            "alpha-sh"
        ));
        assert!(!record_reasoning_drop(
            "https://router.example/v1",
            "DEEPSEEK-TEST-MODEL",
            "ALPHA-SH"
        ));
        assert_eq!(
            excluded_providers("https://router.example/v1", "deepseek-test-model"),
            vec!["alpha-sh".to_string()]
        );
        assert!(excluded_providers("https://router.example/v1", "other-model").is_empty());
        assert!(excluded_providers("https://other.example/v1", "deepseek-test-model").is_empty());
        clear_reasoning_drops_for_tests();
    }
}
