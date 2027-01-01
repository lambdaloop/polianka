//! One voice for what happens to folded originals.
//!
//! Every prompt that mentions the retention promise (the fold nudge, the
//! summarizer instructions, the model-visible system prompt) uses the same
//! sentence so the wording never drifts between them.

/// The retention sentence shared by the fold nudge, the summarizer prompt and
/// the model-visible system prompt.
pub const RETENTION_SENTENCE: &str =
    "Originals stay readable with recall and restorable with fold(unfold=...).";

/// The same sentence as a string literal, for `concat!` (which needs literals
/// at compile time). [`RETENTION_SENTENCE`] is built from this macro, so the
/// literal and the constant cannot disagree.
#[macro_export]
macro_rules! retention_sentence {
    () => {
        "Originals stay readable with recall and restorable with fold(unfold=...)."
    };
}

#[cfg(test)]
mod tests {
    use super::RETENTION_SENTENCE;
    use crate::fold_summary::{FOLD_SUMMARY_INSTRUCTIONS, FOLD_SUMMARY_SYSTEM};
    use crate::folding::{FoldCandidate, render_nudge};

    #[test]
    fn nudge_and_summarizer_share_the_retention_sentence() {
        let nudge = render_nudge(
            &[FoldCandidate {
                start: 0,
                end: 3,
                tokens: 4_000,
                tool_chars: 9_000,
                text_chars: 1_000,
            }],
            5_000,
        );
        assert!(
            nudge.contains(RETENTION_SENTENCE),
            "fold nudge must carry the shared retention sentence"
        );
        assert!(
            FOLD_SUMMARY_INSTRUCTIONS.contains(RETENTION_SENTENCE),
            "summarizer instructions must carry the shared retention sentence"
        );
        assert!(
            FOLD_SUMMARY_SYSTEM.contains(RETENTION_SENTENCE),
            "summarizer system prompt must carry the shared retention sentence"
        );
    }

    #[test]
    fn no_model_facing_prompt_uses_legacy_compaction_words() {
        let nudge = render_nudge(&[], 0);
        for (name, text) in [
            ("fold nudge", nudge.as_str()),
            ("summarizer instructions", FOLD_SUMMARY_INSTRUCTIONS),
            ("summarizer system prompt", FOLD_SUMMARY_SYSTEM),
        ] {
            for word in ["decompress", "conversation_search"] {
                assert!(
                    !text.to_ascii_lowercase().contains(word),
                    "{name} must not use the legacy word {word:?}"
                );
            }
        }
        // The nudge must only name actions the fold tool actually has.
        assert!(!nudge.contains("fold(status)"));
    }
}
