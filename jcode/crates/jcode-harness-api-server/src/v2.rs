//! Harness API v2 capability negotiation.

use serde_json::Value;

/// Caps this bridge can grant. Anything else in `caps_wanted` is ignored.
pub(crate) const SUPPORTED_CAPS: &[&str] = &[
    "ready",
    "lifetime",
    "idempotent_create",
    "msg_ids",
    "tool_timeouts",
    "call_ids_v2",
    "wake_ack",
    "event_seq",
];

/// Caps that also need a daemon capability; refused against an older daemon.
const DAEMON_GATED: &[(&str, &str)] = &[
    ("tool_timeouts", "harness_v2_tools"),
    ("call_ids_v2", "harness_v2_tools"),
    ("wake_ack", "host_wake_owner"),
];

/// Lifetime policy requested in hello.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OnDisconnect {
    Continue,
    Cancel,
    Crash,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Negotiated {
    /// True when hello carried `caps_wanted` (even if empty of grants).
    pub(crate) v2: bool,
    pub(crate) granted: Vec<String>,
    pub(crate) on_disconnect: Option<OnDisconnect>,
}

impl Negotiated {
    pub(crate) fn from_hello(hello: &Value, daemon_caps: &[String]) -> Self {
        let Some(wanted) = hello.get("caps_wanted").and_then(Value::as_array) else {
            return Self::default();
        };
        let granted: Vec<String> = wanted
            .iter()
            .filter_map(Value::as_str)
            .filter(|cap| SUPPORTED_CAPS.contains(cap))
            .filter(|cap| {
                DAEMON_GATED
                    .iter()
                    .all(|(name, needs)| name != cap || daemon_caps.iter().any(|c| c == needs))
            })
            .fold(Vec::new(), |mut acc, cap| {
                if !acc.iter().any(|c| c == cap) {
                    acc.push(cap.to_string());
                }
                acc
            });
        let on_disconnect = if granted.iter().any(|c| c == "lifetime") {
            match hello["lifetime"]["on_disconnect"].as_str() {
                Some("continue") => Some(OnDisconnect::Continue),
                Some("cancel") => Some(OnDisconnect::Cancel),
                Some("crash") => Some(OnDisconnect::Crash),
                _ => None,
            }
        } else {
            None
        };
        Self {
            v2: true,
            granted,
            on_disconnect,
        }
    }

    pub(crate) fn has(&self, cap: &str) -> bool {
        self.granted.iter().any(|c| c == cap)
    }
}

pub(crate) fn base36(mut n: u128) -> String {
    if n == 0 {
        return "0".into();
    }
    let mut out = Vec::new();
    while n > 0 {
        out.push(b"0123456789abcdefghijklmnopqrstuvwxyz"[(n % 36) as usize]);
        n /= 36;
    }
    out.reverse();
    String::from_utf8(out).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn no_caps_wanted_is_legacy() {
        let n = Negotiated::from_hello(&json!({"req":"hello","client":"jcode-ios"}), &[]);
        assert!(!n.v2 && n.granted.is_empty() && n.on_disconnect.is_none());
    }

    #[test]
    fn all_caps_wanted_grants_only_supported() {
        let all = [
            "msg_ids",
            "tool_timeouts",
            "call_ids_v2",
            "lifetime",
            "ready",
            "event_seq",
            "wake_ack",
            "idempotent_create",
        ];
        let n = Negotiated::from_hello(&serde_json::json!({"caps_wanted": all}), &[]);
        assert_eq!(n.granted.len(), SUPPORTED_CAPS.len() - DAEMON_GATED.len());
        assert!(!n.has("tool_timeouts") && !n.has("wake_ack") && !n.has("call_ids_v2"));
        let daemon = [
            "harness_v2_tools".to_string(),
            "host_wake_owner".to_string(),
        ];
        let n = Negotiated::from_hello(&serde_json::json!({"caps_wanted": all}), &daemon);
        assert_eq!(n.granted.len(), SUPPORTED_CAPS.len());
    }

    #[test]
    fn unknown_caps_are_dropped_and_lifetime_parsed() {
        let n = Negotiated::from_hello(
            &json!({"caps_wanted":["ready","bogus","lifetime","ready"],
            "lifetime":{"on_disconnect":"crash"}}),
            &[],
        );
        assert_eq!(n.granted, vec!["ready", "lifetime"]);
        assert_eq!(n.on_disconnect, Some(OnDisconnect::Crash));
    }
}
