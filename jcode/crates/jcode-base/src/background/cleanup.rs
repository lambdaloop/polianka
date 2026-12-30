use super::*;

impl BackgroundTaskManager {
    /// Clean up old task files (older than specified hours).
    pub async fn cleanup(&self, max_age_hours: u64) -> Result<usize> {
        Ok(self
            .cleanup_filtered(max_age_hours, &std::collections::HashSet::new(), false)
            .await?
            .removed_files)
    }

    /// Clean up old task files, skipping running tasks and optionally filtering by status.
    pub async fn cleanup_filtered(
        &self,
        max_age_hours: u64,
        status_filter: &std::collections::HashSet<&str>,
        dry_run: bool,
    ) -> Result<BackgroundCleanupResult> {
        let mut result = BackgroundCleanupResult {
            matched_files: 0,
            removed_files: 0,
            skipped_running_files: 0,
        };
        let cutoff =
            std::time::SystemTime::now() - std::time::Duration::from_secs(max_age_hours * 3600);

        if let Ok(mut entries) = fs::read_dir(&self.output_dir).await {
            while let Ok(Some(entry)) = entries.next_entry().await {
                let path = entry.path();
                let Ok(metadata) = fs::metadata(&path).await else {
                    continue;
                };
                let Ok(modified) = metadata.modified() else {
                    continue;
                };
                if modified >= cutoff {
                    continue;
                }

                let mut associated_status = None;
                if path.extension().and_then(|ext| ext.to_str()) == Some("json") {
                    associated_status = self.read_status_file(&path).await;
                } else if path.extension().and_then(|ext| ext.to_str()) == Some("output")
                    && let Some(task_id) = path.file_stem().and_then(|stem| stem.to_str())
                {
                    associated_status = self.status(task_id).await;
                }

                if let Some(status) = associated_status.as_ref() {
                    if status.status == BackgroundTaskStatus::Running {
                        result.skipped_running_files += 1;
                        continue;
                    }
                    let status_label = match status.status {
                        BackgroundTaskStatus::Running => "running",
                        BackgroundTaskStatus::Completed => "completed",
                        BackgroundTaskStatus::Superseded => "superseded",
                        BackgroundTaskStatus::Failed => "failed",
                    };
                    if !status_filter.is_empty() && !status_filter.contains(status_label) {
                        continue;
                    }
                } else if !status_filter.is_empty() {
                    continue;
                }

                result.matched_files += 1;
                if !dry_run {
                    fs::remove_file(&path).await?;
                    // Remove persisted result metadata and image sidecars with their task file.
                    let stem = path
                        .file_name()
                        .and_then(|name| name.to_str())
                        .and_then(|name| {
                            name.strip_suffix(".output")
                                .or_else(|| name.strip_suffix(".result.json"))
                        });
                    if let Some(task_id) = stem {
                        let sidecar = task_result_sidecar_path(&self.output_dir, task_id);
                        if sidecar != path {
                            let _ = fs::remove_file(sidecar).await;
                        }
                        while let Ok(entries) = fs::read_dir(&self.output_dir).await {
                            let mut removed_any = false;
                            let prefix = format!("{task_id}.img");
                            let mut entries = entries;
                            while let Ok(Some(entry)) = entries.next_entry().await {
                                if let Some(name) = entry.file_name().to_str()
                                    && name.starts_with(&prefix)
                                    && name.ends_with(".bin")
                                {
                                    let _ = fs::remove_file(entry.path()).await;
                                    removed_any = true;
                                }
                            }
                            if !removed_any {
                                break;
                            }
                        }
                    }
                    result.removed_files += 1;
                }
            }
        }

        if dry_run {
            result.removed_files = result.matched_files;
        }

        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn cleanup_reports_removal_failure_instead_of_counting_it() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let manager = BackgroundTaskManager::with_output_dir(dir.path().to_path_buf());
        let unremovable = dir.path().join("nested.output");
        std::fs::create_dir(&unremovable)?;
        assert!(manager.cleanup(0).await.is_err());
        assert!(unremovable.is_dir());
        Ok(())
    }
}
