use anyhow::Result;
use chrono::Utc;

use super::paths::queue_path;
use super::{ScheduleRequest, ScheduledItem, ScheduledQueue};

/// Owner of the persisted schedule queue.
pub struct AmbientManager {
    queue: ScheduledQueue,
}

impl AmbientManager {
    pub fn new() -> Result<Self> {
        Ok(Self {
            queue: ScheduledQueue::load(queue_path()?),
        })
    }

    /// Remove and return only ready items targeted at direct delivery into a
    /// specific resumed or spawned session.
    pub fn take_ready_direct_items(&mut self) -> Vec<ScheduledItem> {
        self.queue.take_ready_direct_items()
    }

    /// Add a schedule request to the queue. Returns the item ID.
    pub fn schedule(&mut self, request: ScheduleRequest) -> Result<String> {
        let item = Self::scheduled_item(request);
        let id = item.id.clone();
        self.queue.try_push(item)?;
        Ok(id)
    }

    pub(super) fn scheduled_item(request: ScheduleRequest) -> ScheduledItem {
        let id = format!("sched_{:032x}", rand::random::<u128>());
        let scheduled_for = request.wake_at.unwrap_or_else(|| {
            Utc::now() + chrono::Duration::minutes(request.wake_in_minutes.unwrap_or(30) as i64)
        });

        ScheduledItem {
            id: id.clone(),
            scheduled_for,
            context: request.context,
            priority: request.priority,
            target: request.target,
            created_by_session: request.created_by_session,
            created_at: Utc::now(),
            working_dir: request.working_dir,
            task_description: request.task_description,
            relevant_files: request.relevant_files,
            git_branch: request.git_branch,
            additional_context: request.additional_context,
        }
    }

    /// Cancel a queued scheduled item by ID.
    pub fn cancel_schedule(&mut self, id: &str) -> Result<Option<ScheduledItem>> {
        self.queue.remove_by_id(id)
    }

    pub fn queue(&self) -> &ScheduledQueue {
        &self.queue
    }
}
