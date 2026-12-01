//! Per-model-family default reasoning effort, configured under
//! `[provider.effort_defaults]`.
//!
//! The values mirror the effort table a supervising host keeps. They are used
//! only where no effort was stored or picked: an explicit pick always wins,
//! an always-on model's `none` resolves to its family default, and `none` is
//! never a default.

use serde::{Deserialize, Serialize};

/// Levels accepted as a default. `none` is deliberately absent: it means "off"
/// and only makes sense as an explicit pick.
pub const EFFORT_DEFAULT_LEVELS: &[&str] = &["minimal", "low", "medium", "high", "xhigh", "max"];

pub const BUILTIN_OPUS_5_5_EFFORT: &str = "medium";
pub const BUILTIN_SONNET_5_5_EFFORT: &str = "high";
pub const BUILTIN_HAIKU_5_5_EFFORT: &str = "xhigh";
pub const BUILTIN_OTHERS_EFFORT: &str = "xhigh";

/// Default effort per model family. Keys in TOML:
/// `"opus-5.5"`, `"sonnet-5.5"`, `"haiku-5.5"`, and `others` for every other model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct EffortDefaults {
    /// Claude Opus 5.5 (`claude-opus-5-5`, `claude-opus-5.5`).
    #[serde(rename = "opus-5.5")]
    pub opus_5_5: String,
    /// Claude Sonnet 5.5.
    #[serde(rename = "sonnet-5.5")]
    pub sonnet_5_5: String,
    /// Claude Haiku 5.5.
    #[serde(rename = "haiku-5.5")]
    pub haiku_5_5: String,
    /// Every model without a family key of its own.
    pub others: String,
}

impl Default for EffortDefaults {
    fn default() -> Self {
        Self {
            opus_5_5: BUILTIN_OPUS_5_5_EFFORT.to_string(),
            sonnet_5_5: BUILTIN_SONNET_5_5_EFFORT.to_string(),
            haiku_5_5: BUILTIN_HAIKU_5_5_EFFORT.to_string(),
            others: BUILTIN_OTHERS_EFFORT.to_string(),
        }
    }
}

impl EffortDefaults {
    /// Family default for `model`. Never `none`. A configured value that is not
    /// a known level falls back to the built-in value for that key.
    pub fn for_model(&self, model: &str) -> String {
        match claude_effort_family_key(model) {
            Some("opus-5.5") => valid_or(&self.opus_5_5, BUILTIN_OPUS_5_5_EFFORT),
            Some("sonnet-5.5") => valid_or(&self.sonnet_5_5, BUILTIN_SONNET_5_5_EFFORT),
            Some("haiku-5.5") => valid_or(&self.haiku_5_5, BUILTIN_HAIKU_5_5_EFFORT),
            _ => valid_or(&self.others, BUILTIN_OTHERS_EFFORT),
        }
    }
}

fn valid_or(value: &str, builtin: &str) -> String {
    let normalized = value.trim().to_ascii_lowercase();
    if EFFORT_DEFAULT_LEVELS.contains(&normalized.as_str()) {
        normalized
    } else {
        builtin.to_string()
    }
}

/// Family key (`opus-5.5`, `sonnet-5.5`, `haiku-5.5`) for a Claude 5.5 model id,
/// or `None` for any other model. Accepts `-` or `.` in the version, a `[1m]`
/// context suffix, and a trailing `-YYYYMMDD` date. `claude-opus-5-50` is not 5.5.
pub fn claude_effort_family_key(model: &str) -> Option<&'static str> {
    let mut id = model.trim().to_ascii_lowercase();
    if let Some(stripped) = id.strip_suffix("[1m]") {
        id = stripped.to_string();
    }
    let id = id.replace('.', "-");
    let id = match id.rsplit_once('-') {
        Some((head, tail)) if tail.len() == 8 && tail.bytes().all(|b| b.is_ascii_digit()) => {
            head.to_string()
        }
        _ => id,
    };
    let rest = id.strip_prefix("claude-")?;
    for (family, key) in [
        ("opus", "opus-5.5"),
        ("sonnet", "sonnet-5.5"),
        ("haiku", "haiku-5.5"),
    ] {
        let Some(after_family) = rest.strip_prefix(family) else {
            continue;
        };
        let Some(after_version) = after_family.strip_prefix("-5-5") else {
            return None;
        };
        let next_is_digit = after_version
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_digit());
        return (!next_is_digit).then_some(key);
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn built_in_family_defaults_are_never_low() {
        let defaults = EffortDefaults::default();
        assert_eq!(defaults.for_model("claude-opus-5-5"), "medium");
        assert_eq!(defaults.for_model("claude-sonnet-5-5"), "high");
        assert_eq!(defaults.for_model("claude-haiku-5-5"), "xhigh");
        assert_eq!(defaults.for_model("gpt-5.6-sol"), "xhigh");
        assert_eq!(defaults.for_model("claude-fable-5"), "xhigh");
    }

    #[test]
    fn family_key_accepts_dotted_bracketed_and_dated_ids() {
        for model in [
            "claude-opus-5-5",
            "claude-opus-5.5",
            "claude-opus-5-5[1m]",
            "claude-opus-5-5-20261122",
            "Claude-Opus-5.5",
        ] {
            assert_eq!(claude_effort_family_key(model), Some("opus-5.5"), "{model}");
        }
        assert_eq!(
            claude_effort_family_key("claude-sonnet-5.5"),
            Some("sonnet-5.5")
        );
        assert_eq!(
            claude_effort_family_key("claude-haiku-5-5"),
            Some("haiku-5.5")
        );
    }

    #[test]
    fn family_key_rejects_other_versions_and_models() {
        for model in [
            "claude-opus-5-50",
            "claude-opus-5-6",
            "claude-opus-5",
            "claude-sonnet-5",
            "claude-sonnet-4-6",
            "claude-fable-5",
            "gpt-5.6-sol",
            "",
        ] {
            assert_eq!(claude_effort_family_key(model), None, "{model}");
        }
    }

    #[test]
    fn configured_values_override_built_in_per_key() {
        let defaults: EffortDefaults =
            serde_json::from_str(r#"{"opus-5.5":"low","others":"high"}"#).unwrap();
        assert_eq!(defaults.for_model("claude-opus-5-5"), "low");
        assert_eq!(defaults.for_model("claude-sonnet-5-5"), "high");
        assert_eq!(defaults.for_model("claude-fable-5"), "high");
    }

    #[test]
    fn invalid_or_none_configured_values_fall_back_to_built_in() {
        let defaults: EffortDefaults =
            serde_json::from_str(r#"{"opus-5.5":"none","sonnet-5.5":"bogus"}"#).unwrap();
        assert_eq!(defaults.for_model("claude-opus-5-5"), "medium");
        assert_eq!(defaults.for_model("claude-sonnet-5-5"), "high");
    }
}
