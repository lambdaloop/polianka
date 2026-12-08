use super::{Tool, ToolContext, ToolOutput};
use crate::ambient::{AmbientManager, Priority, ScheduleRequest, ScheduleTarget, ScheduledItem};
use crate::ambient_runner::AmbientRunnerHandle;
use anyhow::Result;
use async_trait::async_trait;
use chrono::Utc;
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::{Mutex, OnceLock};

/// Shared schedule runner handle used to wake the background loop after
/// queue changes.
static SCHEDULE_RUNNER: OnceLock<Mutex<Option<AmbientRunnerHandle>>> = OnceLock::new();

pub fn init_schedule_runner(handle: AmbientRunnerHandle) {
    if let Ok(mut slot) = SCHEDULE_RUNNER.get_or_init(|| Mutex::new(None)).lock() {
        *slot = Some(handle);
    }
}

pub struct ScheduleTool;

impl Default for ScheduleTool {
    fn default() -> Self {
        Self::new()
    }
}

impl ScheduleTool {
    pub fn new() -> Self {
        Self
    }
}

#[derive(Deserialize)]
struct ScheduleToolInput {
    #[serde(default)]
    action: Option<String>,
    #[serde(default)]
    schedule_id: Option<String>,
    #[serde(default)]
    task: Option<String>,
    #[serde(
        default,
        deserialize_with = "super::serde_coerce::opt_u32_from_string_or_number"
    )]
    wake_in_minutes: Option<u32>,
    #[serde(default)]
    wake_at: Option<String>,
    #[serde(default)]
    priority: Option<String>,
    #[serde(default)]
    relevant_files: Vec<String>,
    #[serde(default)]
    background_context: Option<String>,
    #[serde(default)]
    success_criteria: Option<String>,
    #[serde(default)]
    target: Option<String>,
}

#[async_trait]
impl Tool for ScheduleTool {
    fn name(&self) -> &str {
        "schedule"
    }

    fn description(&self) -> &str {
        "Schedule independent future tasks."
    }

    fn parameters_schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "intent": super::intent_schema_property(),
                "action": {
                    "type": "string",
                    "enum": ["create", "list", "cancel"],
                    "description": "Action to perform. Defaults to create for backwards compatibility."
                },
                "schedule_id": {
                    "type": "string",
                    "description": "Scheduled task ID. Required for action=cancel."
                },
                "task": {
                    "type": "string",
                    "description": "Task. Required for action=create."
                },
                "wake_in_minutes": { "type": "integer" },
                "wake_at": { "type": "string" },
                "priority": {
                    "type": "string",
                    "enum": ["low", "normal", "high"]
                },
                "relevant_files": {
                    "type": "array",
                    "items": { "type": "string" }
                },
                "background_context": {
                    "type": "string",
                    "description": "Optional background context for the scheduled task."
                },
                "success_criteria": { "type": "string" },
                "target": {
                    "type": "string",
                    "enum": ["resume", "spawn"],
                    "description": "Delivery target. Defaults to resuming this session; 'spawn' runs one new child session."
                }
            }
        })
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let params: ScheduleToolInput = serde_json::from_value(input)?;

        match params.action.as_deref().unwrap_or("create") {
            "create" => self.execute_create(params, ctx).await,
            "list" => self.execute_list().await,
            "cancel" => self.execute_cancel(params).await,
            other => anyhow::bail!(
                "Invalid action '{}'. Expected one of: create, list, cancel",
                other
            ),
        }
    }
}

impl ScheduleTool {
    async fn execute_create(
        &self,
        params: ScheduleToolInput,
        ctx: ToolContext,
    ) -> Result<ToolOutput> {
        let task = params
            .task
            .clone()
            .ok_or_else(|| anyhow::anyhow!("task is required for action=create"))?;

        if params.wake_in_minutes.is_none() && params.wake_at.is_none() {
            anyhow::bail!(
                "Either wake_in_minutes or wake_at is required. \
                 This tool is for scheduling future tasks."
            );
        }

        let wake_at = if let Some(ref ts) = params.wake_at {
            Some(
                ts.parse::<chrono::DateTime<Utc>>()
                    .map_err(|e| anyhow::anyhow!("Invalid wake_at timestamp: {}", e))?,
            )
        } else {
            None
        };

        let working_dir = ctx.working_dir.as_ref().map(|p| p.display().to_string());

        let git_branch = ctx
            .working_dir
            .as_ref()
            .and_then(|wd| {
                std::process::Command::new("git")
                    .args(["rev-parse", "--abbrev-ref", "HEAD"])
                    .current_dir(wd)
                    .output()
                    .ok()
            })
            .and_then(|out| {
                if out.status.success() {
                    String::from_utf8(out.stdout)
                        .ok()
                        .map(|s| s.trim().to_string())
                } else {
                    None
                }
            });

        let target = parse_schedule_target(params.target.as_deref(), &ctx.session_id)?;
        let target_summary = format_schedule_target(&target);

        let request = ScheduleRequest {
            wake_in_minutes: params.wake_in_minutes,
            wake_at,
            context: task.clone(),
            priority: parse_priority(params.priority.as_deref()),
            target,
            created_by_session: ctx.session_id.clone(),
            working_dir: working_dir.clone(),
            task_description: Some(task.clone()),
            relevant_files: params.relevant_files.clone(),
            git_branch,
            additional_context: {
                let mut parts = Vec::new();
                if let Some(ref bg) = params.background_context {
                    parts.push(format!("Background: {}", bg));
                }
                if let Some(ref sc) = params.success_criteria {
                    parts.push(format!("Success criteria: {}", sc));
                }
                parts.push(format!("Scheduled by session: {}", ctx.session_id));
                Some(parts.join("\n"))
            },
        };

        let mut manager = AmbientManager::new()?;
        let id = manager.schedule(request)?;
        nudge_schedule_runner();
        // Under a supervisor its timer fires the item (best effort: the
        // next hello resyncs the queue if this fails).
        let queued = manager
            .queue()
            .items()
            .iter()
            .find(|item| item.id == id)
            .cloned();
        if let Some(item) = queued {
            crate::server::supervisor_link::create_schedule(&item).await;
        }

        let when = if let Some(ref ts) = params.wake_at {
            ts.clone()
        } else if let Some(mins) = params.wake_in_minutes {
            format!("in {}", crate::ambient::format_minutes_human(mins))
        } else {
            "unspecified".to_string()
        };

        let mut summary = format!("Scheduled task '{}' for {} (id: {})", task, when, id);
        if let Some(ref wd) = working_dir {
            summary.push_str(&format!("\nWorking directory: {}", wd));
        }
        if !params.relevant_files.is_empty() {
            summary.push_str(&format!(
                "\nRelevant files: {}",
                params.relevant_files.join(", ")
            ));
        }
        summary.push_str(&format!("\nTarget: {}", target_summary));

        Ok(ToolOutput::new(summary).with_title(format!("scheduled: {}", task)))
    }

    async fn execute_list(&self) -> Result<ToolOutput> {
        let manager = AmbientManager::new()?;
        let mut items: Vec<&ScheduledItem> = manager.queue().items().iter().collect();
        items.sort_by_key(|item| item.scheduled_for);

        if items.is_empty() {
            return Ok(ToolOutput::new("No scheduled tasks."));
        }

        let mut summary = format!("{} scheduled task(s):", items.len());
        for item in items {
            summary.push('\n');
            summary.push_str(&format_scheduled_item(item));
        }

        Ok(ToolOutput::new(summary).with_title("scheduled tasks"))
    }

    async fn execute_cancel(&self, params: ScheduleToolInput) -> Result<ToolOutput> {
        let id = params
            .schedule_id
            .as_deref()
            .ok_or_else(|| anyhow::anyhow!("schedule_id is required for action=cancel"))?;

        let mut manager = AmbientManager::new()?;
        let Some(item) = manager.cancel_schedule(id)? else {
            anyhow::bail!("No scheduled task found with id '{}'", id);
        };
        nudge_schedule_runner();
        if item.target.is_direct_delivery() {
            crate::server::supervisor_link::cancel_schedule(&item.id).await;
        }

        Ok(ToolOutput::new(format!(
            "Cancelled scheduled task '{}' for {} (id: {})",
            item.task_description.as_deref().unwrap_or(&item.context),
            item.scheduled_for,
            item.id
        ))
        .with_title(format!("cancelled: {}", item.id)))
    }
}

// ===========================================================================
// Helpers
// ===========================================================================

fn parse_priority(s: Option<&str>) -> Priority {
    match s {
        Some("low") => Priority::Low,
        Some("high") => Priority::High,
        _ => Priority::Normal,
    }
}

fn parse_schedule_target(s: Option<&str>, session_id: &str) -> Result<ScheduleTarget> {
    Ok(match s {
        Some("spawn") => ScheduleTarget::Spawn {
            parent_session_id: session_id.to_string(),
        },
        Some("resume") | None => ScheduleTarget::Session {
            session_id: session_id.to_string(),
        },
        Some(other) => anyhow::bail!("Invalid target '{}'. Expected one of: resume, spawn", other),
    })
}

fn format_schedule_target(target: &ScheduleTarget) -> String {
    match target {
        ScheduleTarget::Ambient => "legacy ambient target (not delivered)".to_string(),
        ScheduleTarget::Session { session_id } => format!("resume session {}", session_id),
        ScheduleTarget::Spawn { parent_session_id } => {
            format!("spawn one child session from {}", parent_session_id)
        }
    }
}

fn format_scheduled_item(item: &ScheduledItem) -> String {
    format!(
        "- {} | {} | {:?} | {} | {}",
        item.id,
        item.scheduled_for,
        item.priority,
        format_schedule_target(&item.target),
        item.task_description.as_deref().unwrap_or(&item.context)
    )
}

pub(super) fn nudge_schedule_runner() {
    let runner = SCHEDULE_RUNNER
        .get_or_init(|| Mutex::new(None))
        .lock()
        .ok()
        .and_then(|slot| slot.clone());
    if let Some(runner) = runner {
        runner.nudge();
    }
}
#[cfg(test)]
#[path = "schedule/tests.rs"]
mod tests;
