use anyhow::Result;
use chrono::Utc;
use std::path::PathBuf;

use super::ScheduledItem;
use crate::storage;

#[cfg(test)]
#[path = "queue_transaction_tests.rs"]
mod queue_transaction_tests;

// ---------------------------------------------------------------------------
// ScheduledQueue
// ---------------------------------------------------------------------------

/// Read the queue entry by entry. Timed todo reviews (`todo_review` targets)
/// were removed with item-level blockers, and one unreadable legacy entry must
/// not cost the user every other scheduled task. A file that is not a JSON
/// list is still an error, so corruption never reads as an empty queue.
fn read_queue(path: &std::path::Path) -> Result<Vec<ScheduledItem>> {
    let entries: Vec<serde_json::Value> = storage::read_json(path)?;
    Ok(entries
        .into_iter()
        .filter_map(|entry| match serde_json::from_value(entry) {
            Ok(item) => Some(item),
            Err(error) => {
                crate::logging::warn(&format!(
                    "Dropping unreadable scheduled item from {}: {error}",
                    path.display()
                ));
                None
            }
        })
        .collect())
}

pub struct ScheduledQueue {
    items: Vec<ScheduledItem>,
    path: PathBuf,
}

impl ScheduledQueue {
    pub fn load(path: PathBuf) -> Self {
        let items: Vec<ScheduledItem> = if path.exists() {
            read_queue(&path).unwrap_or_default()
        } else {
            Vec::new()
        };
        Self { items, path }
    }

    /// Lock a separate stable inode: atomic JSON replacement must not replace
    /// the inode carrying the lock. Reload under lock, and publish only after
    /// the entire mutation was durably saved. Never write a cached snapshot.
    pub(super) fn transact<T>(
        &mut self,
        update: impl FnOnce(&mut Vec<ScheduledItem>) -> Result<T>,
    ) -> Result<T> {
        if let Some(parent) = self.path.parent() {
            storage::ensure_dir(parent)?;
        }
        let lock = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(self.path.with_extension("json.lock"))?;
        lock.lock()?;
        let mut latest = if self.path.exists() {
            read_queue(&self.path)?
        } else {
            Vec::new()
        };
        let before = latest.clone();
        let result = update(&mut latest)?;
        if latest != before {
            storage::write_json(&self.path, &latest)?;
        }
        self.items = latest;
        Ok(result)
    }

    pub fn try_push(&mut self, item: ScheduledItem) -> Result<()> {
        self.transact(|items| {
            items.push(item);
            Ok(())
        })
    }

    pub fn push(&mut self, item: ScheduledItem) {
        if let Err(error) = self.try_push(item) {
            crate::logging::warn(&format!("Failed to persist scheduled item: {error:#}"));
        }
    }

    pub fn remove_by_id(&mut self, id: &str) -> Result<Option<ScheduledItem>> {
        self.transact(|items| {
            Ok(items
                .iter()
                .position(|item| item.id == id)
                .map(|index| items.remove(index)))
        })
    }

    fn take_ready(&mut self, direct_only: bool) -> Result<Vec<ScheduledItem>> {
        self.transact(|items| {
            let now = Utc::now();
            let (mut ready, remaining): (Vec<_>, Vec<_>) =
                std::mem::take(items).into_iter().partition(|item| {
                    item.scheduled_for <= now && (!direct_only || item.target.is_direct_delivery())
                });
            *items = remaining;
            ready.sort_by(|a, b| {
                b.priority
                    .cmp(&a.priority)
                    .then_with(|| a.scheduled_for.cmp(&b.scheduled_for))
            });
            Ok(ready)
        })
    }

    pub fn pop_ready(&mut self) -> Vec<ScheduledItem> {
        self.take_ready(false).unwrap_or_else(|error| {
            crate::logging::warn(&format!("Failed to claim scheduled items: {error:#}"));
            Vec::new()
        })
    }

    pub fn take_ready_direct_items(&mut self) -> Vec<ScheduledItem> {
        self.take_ready(true).unwrap_or_else(|error| {
            crate::logging::warn(&format!(
                "Failed to claim direct scheduled items: {error:#}"
            ));
            Vec::new()
        })
    }

    pub fn peek_next(&self) -> Option<&ScheduledItem> {
        self.items.iter().min_by_key(|i| i.scheduled_for)
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn items(&self) -> &[ScheduledItem] {
        &self.items
    }
}
