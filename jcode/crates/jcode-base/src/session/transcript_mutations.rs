use super::{Session, StoredMessage};
use std::sync::Arc;

impl Session {
    /// A transcript edit changes which message each fold covers. The live
    /// manager keeps its own copy of the folds plus the revision display
    /// caches key on, so it must move with the persisted state.
    fn notify_compaction_transcript_edit(&self, edit: TranscriptEdit) {
        let Some(manager) = crate::compaction::live_session::resolve(&self.id) else {
            return;
        };
        if let Ok(mut manager) = manager.try_write() {
            match edit {
                TranscriptEdit::Insert(index) => manager.on_transcript_insert(index),
                TranscriptEdit::Truncate(len) => manager.on_transcript_truncate(len),
                TranscriptEdit::Replace => manager.on_transcript_replace(),
            }
        }
        crate::compaction::live_session::mark_dirty(&self.id);
    }

    fn retain_transcript_folds(&mut self, len: usize) {
        if let Some(state) = self.compaction.as_mut() {
            if state
                .folds
                .iter()
                .any(|fold| fold.start >= len || fold.end >= len)
            {
                Arc::make_mut(state)
                    .folds
                    .retain(|fold| fold.start < len && fold.end < len);
            }
        }
    }

    pub fn insert_message(&mut self, index: usize, message: StoredMessage) {
        self.messages.insert(index, message);
        // Reload may insert a missing tool result near the tail. That repair
        // must not invalidate unrelated folds over older history.
        if let Some(state) = self.compaction.as_mut()
            && state.folds.iter().any(|fold| index <= fold.end)
        {
            Arc::make_mut(state).folds.retain_mut(|fold| {
                if index <= fold.start {
                    fold.start = fold.start.saturating_add(1);
                    fold.end = fold.end.saturating_add(1);
                    true
                } else {
                    index > fold.end
                }
            });
        }
        self.notify_compaction_transcript_edit(TranscriptEdit::Insert(index));
        self.mark_memory_profile_dirty();
        self.mark_messages_full_dirty();
    }

    pub fn replace_messages(&mut self, messages: Vec<StoredMessage>) {
        self.messages = messages;
        self.retain_transcript_folds(0);
        self.notify_compaction_transcript_edit(TranscriptEdit::Replace);
        self.mark_memory_profile_dirty();
        self.mark_messages_full_dirty();
    }

    pub fn truncate_messages(&mut self, len: usize) {
        if len < self.messages.len() {
            self.messages.truncate(len);
            self.retain_transcript_folds(len);
            self.notify_compaction_transcript_edit(TranscriptEdit::Truncate(len));
            self.mark_memory_profile_dirty();
            self.mark_messages_full_dirty();
        }
    }
}

/// One transcript edit a live manager has to mirror.
#[derive(Clone, Copy)]
enum TranscriptEdit {
    Insert(usize),
    Truncate(usize),
    Replace,
}
