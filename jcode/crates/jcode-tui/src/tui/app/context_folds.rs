//! Collapsed transcript rows for active context folds.
//!
//! The compaction engine owns the fold list. The TUI learns it from
//! `ServerEvent::ContextState` (remote) or the in-process manager (local) and
//! renders one collapsed row per active fold, e.g.
//! `f12 m00040-m00092 model 3.3k summary`. The row is the client-side entry
//! point for fold actions, which ride the existing runtime command path:
//! `/compact unfold f12`, `/compact pin f12`, `/compact unpin f12`.

use super::*;

/// One active fold as the transcript renders it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct FoldRow {
    pub id: u64,
    /// Zero-based inclusive transcript ordinal of the first folded message.
    pub start: usize,
    /// Zero-based inclusive transcript ordinal of the last folded message.
    pub end: usize,
    /// `model` or `extractive`.
    pub kind: String,
    /// Whether the engine folded this span on its own.
    pub auto: bool,
    /// Size of the replacement summary, in chars.
    pub summary_chars: u64,
}

impl FoldRow {
    pub(crate) fn from_wire(fold: crate::protocol::ContextStateFold) -> Self {
        Self {
            id: fold.id,
            start: fold.start,
            end: fold.end,
            kind: fold.kind,
            auto: fold.auto,
            summary_chars: fold.summary_chars,
        }
    }

    /// `f12`, the reference fold actions accept.
    pub(crate) fn reference(&self) -> String {
        format!("f{}", self.id)
    }

    /// Inclusive transcript range, `m00040-m00092`.
    pub(crate) fn range_label(&self) -> String {
        format!("m{:05}-m{:05}", self.start, self.end)
    }

    /// Tokens the fold's replacement summary costs in the next request.
    pub(crate) fn summary_tokens(&self) -> u64 {
        self.summary_chars / crate::compaction::CHARS_PER_TOKEN as u64
    }

    /// The collapsed transcript row text.
    pub(crate) fn collapsed_row_text(&self) -> String {
        let kind = if self.kind.is_empty() {
            "fold"
        } else {
            self.kind.as_str()
        };
        format!(
            "{} {} {} {} summary",
            self.reference(),
            self.range_label(),
            kind,
            format_fold_tokens(self.summary_tokens()),
        )
    }
}

/// Compact token count for a fold row: `950`, `3.3k`, `1.2m`.
pub(crate) fn format_fold_tokens(tokens: u64) -> String {
    const THOUSAND: u64 = 1_000;
    const MILLION: u64 = 1_000_000;
    let scaled = |value: u64, unit: u64, suffix: &str| {
        let text = format!("{:.1}", value as f64 / unit as f64);
        let text = text.strip_suffix(".0").unwrap_or(&text).to_string();
        format!("{text}{suffix}")
    };
    if tokens >= MILLION {
        scaled(tokens, MILLION, "m")
    } else if tokens >= THOUSAND {
        scaled(tokens, THOUSAND, "k")
    } else {
        tokens.to_string()
    }
}

impl App {
    /// Apply the active fold list published with `context_state`.
    ///
    /// Returns whether the transcript changed. Rows for folds that are no
    /// longer active are removed, so an unfold drops its row.
    pub(crate) fn apply_context_folds(&mut self, folds: Vec<FoldRow>) -> bool {
        self.context_folds = folds;
        self.sync_fold_rows_into_transcript()
    }

    /// Re-read the active folds from the in-process engine (local mode).
    pub(crate) fn sync_local_context_folds(&mut self) -> bool {
        let folds: Vec<FoldRow> = self
            .registry
            .compaction()
            .try_read()
            .map(|manager| {
                crate::agent::compaction::context_state_wire_folds(manager.folds())
                    .into_iter()
                    .map(FoldRow::from_wire)
                    .collect()
            })
            .unwrap_or_default();
        self.apply_context_folds(folds)
    }

    /// Keep exactly one collapsed row per active fold in `display_messages`.
    pub(super) fn sync_fold_rows_into_transcript(&mut self) -> bool {
        let active: Vec<(u64, String)> = self
            .context_folds
            .iter()
            .map(|fold| (fold.id, fold.collapsed_row_text()))
            .collect();
        let mut changed = false;

        let stale: Vec<(u64, String)> = self
            .fold_rows_pushed
            .iter()
            .filter(|pushed| !active.contains(pushed))
            .cloned()
            .collect();
        for (_, text) in stale {
            if let Some(idx) = self
                .display_messages
                .iter()
                .rposition(|message| message.role == "system" && message.content == text)
            {
                self.remove_display_message(idx);
                changed = true;
            }
        }
        self.fold_rows_pushed
            .retain(|pushed| active.contains(pushed));

        for entry in active {
            if self.fold_rows_pushed.contains(&entry) {
                continue;
            }
            self.push_display_message(DisplayMessage::system(entry.1.clone()));
            self.fold_rows_pushed.push(entry);
            changed = true;
        }
        changed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: u64, start: usize, end: usize, kind: &str, summary_chars: u64) -> FoldRow {
        FoldRow {
            id,
            start,
            end,
            kind: kind.to_string(),
            auto: false,
            summary_chars,
        }
    }

    #[test]
    fn collapsed_row_text_matches_the_fold_row_shape() {
        let fold = row(12, 40, 92, "model", 13_200);
        assert_eq!(fold.reference(), "f12");
        assert_eq!(fold.range_label(), "m00040-m00092");
        assert_eq!(fold.summary_tokens(), 3_300);
        assert_eq!(
            fold.collapsed_row_text(),
            "f12 m00040-m00092 model 3.3k summary"
        );
    }

    #[test]
    fn fold_token_formatting_is_compact() {
        assert_eq!(format_fold_tokens(0), "0");
        assert_eq!(format_fold_tokens(950), "950");
        assert_eq!(format_fold_tokens(1_000), "1k");
        assert_eq!(format_fold_tokens(3_300), "3.3k");
        assert_eq!(format_fold_tokens(12_000), "12k");
        assert_eq!(format_fold_tokens(1_200_000), "1.2m");
    }

    #[test]
    fn wire_fold_rows_render_one_collapsed_row_each() {
        let folds = vec![
            crate::protocol::ContextStateFold {
                id: 3,
                start: 0,
                end: 12,
                kind: "extractive".to_string(),
                auto: true,
                summary_chars: 4_000,
            },
            crate::protocol::ContextStateFold {
                id: 12,
                start: 40,
                end: 92,
                kind: "model".to_string(),
                auto: false,
                summary_chars: 13_200,
            },
        ];
        let rows: Vec<FoldRow> = folds.into_iter().map(FoldRow::from_wire).collect();
        assert_eq!(
            rows[0].collapsed_row_text(),
            "f3 m00000-m00012 extractive 1k summary"
        );
        assert_eq!(
            rows[1].collapsed_row_text(),
            "f12 m00040-m00092 model 3.3k summary"
        );
    }

    fn fold_row_texts(app: &App) -> Vec<String> {
        app.display_messages()
            .iter()
            .filter(|message| message.role == "system")
            .map(|message| message.content.clone())
            .collect()
    }

    #[test]
    fn active_folds_render_one_collapsed_row_and_do_not_duplicate() {
        let mut app = crate::tui::app::tests::create_test_app();
        let fold = FoldRow {
            id: 12,
            start: 40,
            end: 92,
            kind: "model".to_string(),
            auto: false,
            summary_chars: 13_200,
        };

        assert!(app.apply_context_folds(vec![fold.clone()]));
        assert_eq!(
            fold_row_texts(&app),
            vec!["f12 m00040-m00092 model 3.3k summary".to_string()]
        );
        // A repeated `context_state` for the same fold must not add a row.
        assert!(!app.apply_context_folds(vec![fold]));
        assert_eq!(
            fold_row_texts(&app),
            vec!["f12 m00040-m00092 model 3.3k summary".to_string()]
        );
    }

    #[test]
    fn unfolding_a_fold_drops_its_collapsed_row() {
        let mut app = crate::tui::app::tests::create_test_app();
        let fold = FoldRow {
            id: 3,
            start: 0,
            end: 12,
            kind: "extractive".to_string(),
            auto: true,
            summary_chars: 4_000,
        };
        app.apply_context_folds(vec![fold]);
        assert_eq!(
            fold_row_texts(&app),
            vec!["f3 m00000-m00012 extractive 1k summary".to_string()]
        );

        // The engine published an empty fold list: the fold was unfolded.
        assert!(app.apply_context_folds(Vec::new()));
        assert!(fold_row_texts(&app).is_empty());
    }

    #[test]
    fn replacing_the_transcript_redraws_active_fold_rows() {
        let mut app = crate::tui::app::tests::create_test_app();
        app.apply_context_folds(vec![FoldRow {
            id: 1,
            start: 0,
            end: 4,
            kind: "model".to_string(),
            auto: false,
            summary_chars: 800,
        }]);
        // A History resync replaces the transcript wholesale.
        app.replace_display_messages(vec![DisplayMessage::user("fresh history")]);
        assert_eq!(
            fold_row_texts(&app),
            vec!["f1 m00000-m00004 model 200 summary".to_string()]
        );
    }
}
