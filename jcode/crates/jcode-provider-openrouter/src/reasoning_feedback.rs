//! Route feedback for upstreams that silently drop requested reasoning.
//!
//! OpenRouter-style exchanges (Architect Inference among them) can hand a
//! request to an upstream that accepts `reasoning_effort` but streams a final
//! answer with no reasoning at all. That leaves tool-call turns without any
//! chain of thought to replay, which makes long tool loops lose the model's
//! plan. When a stream finishes successfully without any reasoning even though
//! the request asked for it, record the upstream provider for this endpoint and
//! model. A single drop is only a warning; repeated drops within the window
//! exclude the provider from subsequent requests until the entry expires, so a
//! transient response does not ban a mostly healthy upstream for the whole
//! window.

use serde_json::Value;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

/// How long a recorded drop counts toward the exclusion threshold, and how long
/// an excluded upstream stays out after its latest drop.
pub const REASONING_DROP_TTL_SECS: u64 = 15 * 60;
/// Repeated reasoning-free responses within the window before an upstream is
/// excluded from reasoning requests.
pub const REASONING_DROP_EXCLUSION_THRESHOLD: u32 = 2;

static REASONING_DROPS: LazyLock<Mutex<HashMap<String, HashMap<String, StoredDrop>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[derive(Clone)]
struct StoredDrop {
    provider: String,
    recorded_at: Instant,
    drop_count: u32,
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

/// Providers observed on the Architect exchange to accept unsourced readable
/// reasoning in structured fields (`reasoning_content` / `reasoning_details`)
/// even when the details carry no `source`. Other providers strip unsourced
/// structured fields, so replay their readable reasoning through a system
/// continuity message instead. Unknown providers use that safe fallback too.
pub fn provider_accepts_unsourced_reasoning(provider: &str) -> bool {
    matches!(
        provider.trim().to_ascii_lowercase().as_str(),
        "blackfuel" | "marscompute" | "valar"
    )
}

/// Record that `provider` finished a reasoning request without any reasoning.
/// Returns true when this drop reaches the exclusion threshold for the first
/// time and is worth logging.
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
    let entry = entries.entry(provider_key).or_insert_with(|| StoredDrop {
        provider: provider.to_string(),
        recorded_at: now,
        drop_count: 0,
    });
    entry.recorded_at = now;
    entry.drop_count = entry.drop_count.saturating_add(1);
    entry.drop_count == REASONING_DROP_EXCLUSION_THRESHOLD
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
        .filter(|entry| entry.drop_count >= REASONING_DROP_EXCLUSION_THRESHOLD)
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
    use std::sync::Mutex;

    static FEEDBACK_TEST_LOCK: Mutex<()> = Mutex::new(());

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
    fn unsourced_structured_replay_capability_is_provider_scoped() {
        assert!(provider_accepts_unsourced_reasoning("blackfuel"));
        assert!(provider_accepts_unsourced_reasoning("MARSCOMPUTE"));
        assert!(provider_accepts_unsourced_reasoning(" valar "));
        assert!(!provider_accepts_unsourced_reasoning("alpha-sh"));
        assert!(!provider_accepts_unsourced_reasoning("asari-ai"));
        assert!(!provider_accepts_unsourced_reasoning("unknown-provider"));
        assert!(!provider_accepts_unsourced_reasoning(""));
    }

    #[test]
    fn reasoning_drop_feedback_is_scoped_to_endpoint_and_model() {
        let _guard = FEEDBACK_TEST_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        clear_reasoning_drops_for_tests();
        assert!(!record_reasoning_drop(
            "https://router.example/v1/",
            "deepseek-test-model",
            "alpha-sh"
        ));
        assert!(record_reasoning_drop(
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

    #[test]
    fn single_reasoning_drop_is_not_an_exclusion_yet() {
        let _guard = FEEDBACK_TEST_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        clear_reasoning_drops_for_tests();
        assert!(!record_reasoning_drop(
            "https://router.example/v1",
            "deepseek-test-model",
            "alpha-sh"
        ));
        assert!(excluded_providers("https://router.example/v1", "deepseek-test-model").is_empty());
        assert!(!record_reasoning_drop(
            "https://router.example/v1",
            "deepseek-test-model",
            "beta-sh"
        ));
        assert!(excluded_providers("https://router.example/v1", "deepseek-test-model").is_empty());
        assert!(record_reasoning_drop(
            "https://router.example/v1",
            "deepseek-test-model",
            "alpha-sh"
        ));
        assert_eq!(
            excluded_providers("https://router.example/v1", "deepseek-test-model"),
            vec!["alpha-sh".to_string()]
        );
        clear_reasoning_drops_for_tests();
    }
}
