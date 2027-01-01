//! Corpus regression over real saved sessions (read-only).
//!
//! The saved session corpus is user state, so these tests never rewrite files.
//! They skip cleanly when no corpus is present (CI has fixtures instead).
//! Point `JCODE_CORPUS_DIR` at a corpus directory to override
//! `~/.jcode/sessions`, and set `JCODE_CORPUS_FULL=1` to include the very large
//! snapshots (tens of MB) and the inflation checks.

use super::*;
use crate::compaction::CompactionManager;
use jcode_compaction_core::folding::{message_ref, parse_ref};
use std::path::PathBuf;

fn corpus_dir() -> Option<PathBuf> {
    if let Ok(dir) = std::env::var("JCODE_CORPUS_DIR") {
        let path = PathBuf::from(dir);
        return path.is_dir().then_some(path);
    }
    let home = std::env::var_os("HOME")?;
    let path = PathBuf::from(home).join(".jcode").join("sessions");
    path.is_dir().then_some(path)
}

fn corpus_sessions() -> Vec<PathBuf> {
    let Some(dir) = corpus_dir() else {
        return Vec::new();
    };
    let mut paths: Vec<PathBuf> = std::fs::read_dir(&dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "json"))
        .collect();
    paths.sort();
    paths
}

fn full_corpus_enabled() -> bool {
    std::env::var("JCODE_CORPUS_FULL").is_ok_and(|value| value == "1")
}

#[test]
fn fold_corpus_loads_and_keeps_fold_invariants() {
    let paths = corpus_sessions();
    if paths.is_empty() {
        eprintln!("fold corpus regression: no corpus present, skipping");
        return;
    }
    let include_large = full_corpus_enabled();
    let mut checked = 0usize;
    let mut total_folds = 0usize;
    for path in paths {
        let bytes = std::fs::metadata(&path).map(|meta| meta.len()).unwrap_or(0);
        if !include_large && bytes > 8 * 1024 * 1024 {
            continue;
        }
        let session = Session::load_from_path(&path)
            .unwrap_or_else(|error| panic!("{}: load failed: {error}", path.display()));
        let messages = session.messages_for_provider_uncached();
        if let Some(state) = session.compaction.as_deref() {
            let mut ids = std::collections::HashSet::new();
            for fold in &state.folds {
                assert!(
                    ids.insert(fold.id),
                    "{}: duplicate fold id {}",
                    path.display(),
                    fold.id
                );
                assert!(
                    fold.start <= fold.end,
                    "{}: fold {} has start {} > end {}",
                    path.display(),
                    fold.id,
                    fold.start,
                    fold.end
                );
                assert!(
                    fold.end < messages.len(),
                    "{}: fold {} ends at {} beyond {} messages",
                    path.display(),
                    fold.id,
                    fold.end,
                    messages.len()
                );
                let rendered = message_ref(fold.start);
                assert_eq!(parse_ref(&rendered).unwrap(), fold.start);
                if fold.active {
                    assert!(
                        !fold.summary.trim().is_empty(),
                        "{}: active fold {} has an empty summary",
                        path.display(),
                        fold.id
                    );
                }
                total_folds += 1;
            }
            let mut active: Vec<_> = state.folds.iter().filter(|fold| fold.active).collect();
            active.sort_by_key(|fold| fold.start);
            for pair in active.windows(2) {
                assert!(
                    pair[0].end < pair[1].start,
                    "{}: active folds {} and {} overlap",
                    path.display(),
                    pair[0].id,
                    pair[1].id
                );
            }
            // Restoring must never panic and must keep the rendered view finite.
            let mut manager = CompactionManager::new();
            manager.restore_persisted_state_with(state, &messages);
            let snapshot = manager.context_snapshot_with(&messages);
            // Unmeasured static prefixes charge SYSTEM_OVERHEAD_TOKENS; the
            // per-message bound is generous so images and legacy summaries fit.
            // A legacy summary payload (including an OpenAI native compaction
            // checkpoint, charged OPENAI_COMPACTION_TOKEN_COST) is on top.
            let overhead = jcode_compaction_core::SYSTEM_OVERHEAD_TOKENS as u64
                + jcode_compaction_core::OPENAI_COMPACTION_TOKEN_COST as u64;
            assert!(
                snapshot.estimated_tokens
                    <= overhead + (messages.len() as u64).saturating_mul(2_000),
                "{}: estimated tokens {} implausible for {} messages",
                path.display(),
                snapshot.estimated_tokens,
                messages.len()
            );
        }
        checked += 1;
    }
    eprintln!("fold corpus regression: checked {checked} sessions, {total_folds} folds");
    assert!(checked > 0 || !full_corpus_enabled());
}

/// The three sessions that motivated the audit must not fall back to the naive
/// `chars / 4` estimate once folds are restored into the manager.
#[test]
fn fold_corpus_inflation_sessions_estimate_from_folds() {
    if !full_corpus_enabled() {
        return;
    }
    let paths = corpus_sessions();
    let mut checked = 0usize;
    for path in paths {
        let name = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("");
        if !name.contains("microbe")
            && !name.contains("elephant")
            && !name.contains("sauropod")
        {
            continue;
        }
        let session = Session::load_from_path(&path)
            .unwrap_or_else(|error| panic!("{}: load failed: {error}", path.display()));
        let Some(state) = session.compaction.clone() else {
            continue;
        };
        if state.folds.is_empty() {
            continue;
        }
        let messages = session.messages_for_provider_uncached();
        let naive_chars: usize = messages
            .iter()
            .map(jcode_compaction_core::message_char_count)
            .sum();
        let naive_tokens = naive_chars / jcode_compaction_core::CHARS_PER_TOKEN;
        let mut manager = CompactionManager::new();
        manager.restore_persisted_state_with(state.as_ref(), &messages);
        let snapshot = manager.context_snapshot_with(&messages);
        assert!(
            snapshot.folded_chars_saved > 0,
            "{}: no folded chars saved",
            path.display()
        );
        assert!(
            snapshot.estimated_tokens * 4 < naive_tokens as u64,
            "{}: estimate {} is not meaningfully below naive {}",
            path.display(),
            snapshot.estimated_tokens,
            naive_tokens
        );
        checked += 1;
    }
    assert!(checked > 0, "expected the inflation sessions in the corpus");
}
