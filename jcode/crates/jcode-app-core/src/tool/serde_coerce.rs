//! Lenient serde deserializers for tool-input fields.
//!
//! Some providers (notably Claude's tool calling) emit numeric tool arguments
//! as JSON *strings* (e.g. `{"delay": "5"}` instead of `{"delay": 5}`) even when
//! the tool's JSON schema declares the field as `integer`. `serde_json` is
//! strict by default and rejects these, which causes the whole tool call to fail.
//!
//! Apply with `#[serde(deserialize_with = ...)]` on fields whose schema
//! declares a numeric type.

use serde::{Deserialize, Deserializer, de};

/// Deserialize an `Option<u32>` from either a JSON number, a numeric string,
/// or null/missing. Empty strings deserialize to `None`.
pub fn opt_u32_from_string_or_number<'de, D>(deserializer: D) -> Result<Option<u32>, D::Error>
where
    D: Deserializer<'de>,
{
    // Accept null, missing, number, or string.
    let value: Option<serde_json::Value> = Option::deserialize(deserializer)?;
    match value {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::String(s)) if s.trim().is_empty() => Ok(None),
        Some(serde_json::Value::String(s)) => s
            .trim()
            .parse::<u32>()
            .map(Some)
            .map_err(|_| de::Error::custom(format!("string {:?} is not a valid u32", s.trim()))),
        Some(serde_json::Value::Number(n)) => {
            if let Some(u) = n.as_u64() {
                u32::try_from(u)
                    .map(Some)
                    .map_err(|_| de::Error::custom(format!("number {u} out of range for u32")))
            } else if let Some(f) = n.as_f64() {
                if f.fract() == 0.0 && f >= 0.0 && f <= f64::from(u32::MAX) {
                    Ok(Some(f as u32))
                } else {
                    Err(de::Error::custom(format!("number {f} is not a valid u32")))
                }
            } else {
                Err(de::Error::custom("number is not a valid u32"))
            }
        }
        Some(other) => Err(de::Error::custom(format!(
            "expected u32 or numeric string, got {other}"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct Demo {
        #[serde(default, deserialize_with = "opt_u32_from_string_or_number")]
        maybe: Option<u32>,
    }

    #[test]
    fn rejects_garbage_string() {
        let r: Result<Demo, _> = serde_json::from_value(serde_json::json!({"maybe": "abc"}));
        assert!(r.is_err());
    }

    #[test]
    fn optional_handles_null_empty_string_and_values() {
        let d: Demo = serde_json::from_value(serde_json::json!({})).unwrap();
        assert_eq!(d.maybe, None);
        let d: Demo = serde_json::from_value(serde_json::json!({"maybe": null})).unwrap();
        assert_eq!(d.maybe, None);
        let d: Demo = serde_json::from_value(serde_json::json!({"maybe": ""})).unwrap();
        assert_eq!(d.maybe, None);
        let d: Demo = serde_json::from_value(serde_json::json!({"maybe": "7"})).unwrap();
        assert_eq!(d.maybe, Some(7));
        let d: Demo = serde_json::from_value(serde_json::json!({"maybe": 9})).unwrap();
        assert_eq!(d.maybe, Some(9));
    }
}
