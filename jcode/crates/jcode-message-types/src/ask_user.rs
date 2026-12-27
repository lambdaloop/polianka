//! Structured question/answer payloads for the `ask_user` tool.
//!
//! A tool that needs a decision from the person in front of the terminal sends
//! these through the interactive prompt channel. The client renders the
//! questions, and answers come back as one [`AskUserAnswer`] per question, in
//! the same order.

use serde::{Deserialize, Serialize};

/// One selectable answer to an [`AskUserQuestion`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AskUserOption {
    pub id: String,
    pub label: String,
}

/// A single question the user must answer before the tool can continue.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AskUserQuestion {
    pub question: String,
    /// Selectable options. An empty list means a free-form answer only.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<AskUserOption>,
    /// Whether more than one option may be selected.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub multi_select: bool,
}

/// The user's reply to one [`AskUserQuestion`].
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AskUserAnswer {
    /// Ids of the selected options, in the question's option order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub selected_option_ids: Vec<String>,
    /// Free-form answer, or a write-in addition to the selected options.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub write_in: String,
    /// The user dismissed the question without answering.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub skipped: bool,
}

impl AskUserAnswer {
    /// Whether the user actually said anything.
    pub fn is_empty(&self) -> bool {
        self.skipped || (self.selected_option_ids.is_empty() && self.write_in.trim().is_empty())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn answers_omit_empty_fields_and_roundtrip() {
        let answer = AskUserAnswer {
            selected_option_ids: vec!["b".into()],
            write_in: String::new(),
            skipped: false,
        };
        let json = serde_json::to_string(&answer).unwrap();
        assert_eq!(json, r#"{"selected_option_ids":["b"]}"#);
        let decoded: AskUserAnswer = serde_json::from_str(&json).unwrap();
        assert_eq!(decoded, answer);
        assert!(!decoded.is_empty());
        assert!(AskUserAnswer::default().is_empty());
        assert!(
            AskUserAnswer {
                skipped: true,
                write_in: "ignored".into(),
                ..Default::default()
            }
            .is_empty()
        );
    }

    #[test]
    fn question_serializes_multi_select_only_when_set() {
        let question = AskUserQuestion {
            question: "Which files?".into(),
            options: vec![AskUserOption {
                id: "a".into(),
                label: "src/lib.rs".into(),
            }],
            multi_select: true,
        };
        let json = serde_json::to_value(&question).unwrap();
        assert_eq!(json["multi_select"], true);
        assert_eq!(json["options"][0]["label"], "src/lib.rs");
        let free_form = AskUserQuestion {
            question: "Name?".into(),
            options: Vec::new(),
            multi_select: false,
        };
        assert_eq!(
            serde_json::to_string(&free_form).unwrap(),
            r#"{"question":"Name?"}"#
        );
    }
}
