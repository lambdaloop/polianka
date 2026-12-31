//! Applies reasoning-drop route feedback to an outgoing request body.

use jcode_provider_openrouter::reasoning_feedback;
use serde_json::Value;

pub(super) fn apply_reasoning_drop_exclusions(
    request: &mut Value,
    api_base: &str,
    model: &str,
    supports_provider_features: bool,
) {
    if !reasoning_feedback::request_expects_reasoning(request) {
        return;
    }
    let excluded = reasoning_feedback::excluded_providers(api_base, model);
    if excluded.is_empty() {
        return;
    }
    if supports_provider_features {
        apply_openrouter_provider_ignore(request, &excluded);
    }
    apply_exchange_provider_exclusions(request, &excluded);
}

/// Remove quarantine entries we added from a request body so a refused
/// request can be retried against the full eligible market. Returns true when
/// anything in the request changed.
pub(super) fn remove_reasoning_drop_exclusions(request: &mut Value, excluded: &[String]) -> bool {
    if excluded.is_empty() {
        return false;
    }
    let mut changed = remove_openrouter_provider_ignore(request, excluded);
    changed |= remove_exchange_provider_exclusions(request, excluded);
    changed
}

fn contains_provider_ignore(value: &Value, excluded: &[String]) -> bool {
    value.as_str().is_some_and(|provider| {
        excluded
            .iter()
            .any(|candidate| candidate.eq_ignore_ascii_case(provider.trim()))
    })
}

/// Add quarantined upstreams to OpenRouter's `provider.ignore`. An observed
/// session pin puts the dropped provider first in `provider.order` with
/// fallbacks disabled, so drop excluded entries from the order and reopen
/// fallbacks when that happens; otherwise the quarantine alone would leave no
/// eligible provider.
fn apply_openrouter_provider_ignore(request: &mut Value, excluded: &[String]) {
    let mut provider_obj = request
        .get("provider")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let mut ignore = provider_obj
        .get("ignore")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    for provider in excluded {
        if !ignore.iter().any(|value| {
            value
                .as_str()
                .is_some_and(|v| v.eq_ignore_ascii_case(provider))
        }) {
            ignore.push(Value::String(provider.clone()));
        }
    }
    provider_obj.insert("ignore".to_string(), Value::Array(ignore));

    if let Some(order) = provider_obj.get("order").and_then(Value::as_array).cloned() {
        let filtered: Vec<Value> = order
            .iter()
            .filter(|provider| !contains_provider_ignore(provider, excluded))
            .cloned()
            .collect();
        if filtered.len() != order.len() {
            if filtered.is_empty() {
                provider_obj.remove("order");
            } else {
                provider_obj.insert("order".to_string(), Value::Array(filtered));
            }
            provider_obj.insert("allow_fallbacks".to_string(), Value::Bool(true));
        }
    }
    request["provider"] = Value::Object(provider_obj);
}

fn remove_openrouter_provider_ignore(request: &mut Value, excluded: &[String]) -> bool {
    let Some(provider_obj) = request.get_mut("provider").and_then(Value::as_object_mut) else {
        return false;
    };
    let Some(ignore) = provider_obj.get_mut("ignore").and_then(Value::as_array_mut) else {
        return false;
    };
    let before = ignore.len();
    ignore.retain(|value| !contains_provider_ignore(value, excluded));
    let changed = ignore.len() != before;
    if changed && ignore.is_empty() {
        provider_obj.remove("ignore");
        if provider_obj.is_empty() {
            request.as_object_mut().map(|obj| obj.remove("provider"));
        }
    }
    changed
}

/// Add quarantined upstream handles to the Architect exchange candidate
/// exclude list, preserving any user-supplied routing fields.
fn apply_exchange_provider_exclusions(request: &mut Value, excluded: &[String]) {
    let Some(exchange) = request.get_mut("exchange").and_then(Value::as_object_mut) else {
        return;
    };
    let candidates = exchange
        .entry("candidates")
        .or_insert_with(|| Value::Object(serde_json::Map::new()));
    let Some(candidates) = candidates.as_object_mut() else {
        return;
    };
    let providers = candidates
        .entry("providers")
        .or_insert_with(|| Value::Object(serde_json::Map::new()));
    let Some(providers) = providers.as_object_mut() else {
        return;
    };
    let exclude = providers
        .entry("exclude")
        .or_insert_with(|| Value::Array(Vec::new()));
    let Some(exclude) = exclude.as_array_mut() else {
        return;
    };
    for provider in excluded {
        if !exclude.iter().any(|value| {
            value
                .as_str()
                .is_some_and(|v| v.eq_ignore_ascii_case(provider))
        }) {
            exclude.push(Value::String(provider.clone()));
        }
    }
}

fn remove_exchange_provider_exclusions(request: &mut Value, excluded: &[String]) -> bool {
    let Some(exchange) = request.get_mut("exchange").and_then(Value::as_object_mut) else {
        return false;
    };
    let Some(candidates) = exchange
        .get_mut("candidates")
        .and_then(Value::as_object_mut)
    else {
        return false;
    };
    let Some(providers) = candidates
        .get_mut("providers")
        .and_then(Value::as_object_mut)
    else {
        return false;
    };
    let Some(exclude) = providers.get_mut("exclude").and_then(Value::as_array_mut) else {
        return false;
    };
    let before = exclude.len();
    exclude.retain(|value| {
        !value.as_str().is_some_and(|provider| {
            excluded
                .iter()
                .any(|candidate| candidate.eq_ignore_ascii_case(provider.trim()))
        })
    });
    let changed = exclude.len() != before;
    if changed && exclude.is_empty() {
        providers.remove("exclude");
        if providers.is_empty() {
            candidates.remove("providers");
        }
        if candidates.is_empty() {
            exchange.remove("candidates");
        }
    }
    changed
}
