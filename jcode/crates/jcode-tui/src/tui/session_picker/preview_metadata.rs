//! Selected-workspace facts. All filesystem work runs in the preview loader.
use crate::tui::info_widget::{DirtyFile, GitInfo, InfoWidgetData};
use std::io::Read;
use std::time::{Duration, Instant};

const PROBE_TIMEOUT: Duration = Duration::from_secs(12);
const OUTPUT_LIMIT: u64 = 1024 * 1024;

// Fixed script and NUL-framed status avoid shell interpolation and ambiguous
// filenames. A failed status query must never turn into a clean snapshot.
const SCRIPT: &str = r#"
export GIT_OPTIONAL_LOCKS=0 LC_ALL=C
command -v git >/dev/null 2>&1 || exit 43
[ -d "$1" ] || exit 43
cd -- "$1" || exit 43
root=$(git rev-parse --show-toplevel 2>&1) || {
    case "$root" in *'not a git repository'*) exit 42 ;; *) exit 43 ;; esac
}
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || git rev-parse --short HEAD 2>/dev/null) || exit 43
counts=$(git rev-list --left-right --count 'HEAD...@{upstream}' 2>/dev/null) || counts='0 0'
printf 'jcode-git-v1\000%s\000%s\000%s\000' "$root" "$branch" "$counts"
git status --porcelain=v1 -z --untracked-files=all || exit 43
printf '\000'
git diff --numstat HEAD 2>/dev/null || :
"#;

#[derive(Clone)]
pub(super) struct WorkspaceTarget {
    pub dir: Option<String>,
}

impl WorkspaceTarget {
    pub fn for_dir(dir: Option<String>) -> Self {
        Self { dir }
    }
}

pub(super) fn hydrate_workspace(data: &mut InfoWidgetData, target: &WorkspaceTarget) {
    // The persisted directory is a fallback only. The list may have a newer
    // directory after a session's chdir, so prefer the selected index identity.
    let Some(dir) = target.dir.as_deref().or(data.working_dir.as_deref()) else {
        return;
    };
    if let Some(info) = probe_workspace(dir) {
        data.git_info = Some(info);
    }
}

fn probe_workspace(dir: &str) -> Option<GitInfo> {
    let mut child = std::process::Command::new("sh")
        .args(["-c", SCRIPT, "sh", dir])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .ok()?;
    let stdout = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut bytes = Vec::new();
        let _ = stdout.take(OUTPUT_LIMIT).read_to_end(&mut bytes);
        bytes
    });
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if started.elapsed() < PROBE_TIMEOUT => {
                std::thread::sleep(Duration::from_millis(10));
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    let bytes = reader.join().ok()?;
    if !status.success() {
        return None;
    }
    parse(&bytes)
}

fn parse(bytes: &[u8]) -> Option<GitInfo> {
    let mut fields = bytes.splitn(5, |b| *b == 0);
    if fields.next()? != b"jcode-git-v1" {
        return None;
    }
    let root = String::from_utf8_lossy(fields.next()?).into_owned();
    let branch = String::from_utf8_lossy(fields.next()?).into_owned();
    let counts = String::from_utf8_lossy(fields.next()?);
    let mut counts = counts.split_whitespace();
    let mut info = GitInfo {
        repo_root: Some(root.into()),
        branch,
        ahead: counts.next()?.parse().ok()?,
        behind: counts.next()?.parse().ok()?,
        ..Default::default()
    };
    let mut records = fields.next()?.split(|b| *b == 0);
    loop {
        let record = records.next()?;
        if record.is_empty() {
            break;
        }
        if record.len() < 4 || record[2] != b' ' {
            return None;
        }
        let x = record[0];
        let y = record[1];
        if x == b'?' {
            info.untracked += 1;
        } else {
            if x != b' ' {
                info.staged += 1;
            }
            if y != b' ' {
                info.modified += 1;
            }
        }
        let path = String::from_utf8_lossy(&record[3..]).into_owned();
        if x == b'R' || x == b'C' || y == b'R' || y == b'C' {
            records.next()?;
        }
        info.dirty_total += 1;
        if info.dirty_files.len() < 10 {
            info.dirty_files.push(DirtyFile::new(
                crate::tui::app::helpers::porcelain_status_letter(x, y),
                path,
            ));
        }
    }
    let numstat = records.collect::<Vec<_>>().join(&0);
    let text = String::from_utf8_lossy(&numstat);
    let stats = crate::tui::app::helpers::parse_numstat(&text);
    for (added, removed) in stats.values() {
        info.added_total += added.unwrap_or(0);
        info.removed_total += removed.unwrap_or(0);
    }
    for file in &mut info.dirty_files {
        if let Some(&(added, removed)) = stats.get(&file.path) {
            file.added = added;
            file.removed = removed;
        }
    }
    Some(info)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_workspace_git_uses_selected_directory_not_process_cwd() {
        let repo = tempfile::tempdir().unwrap();
        let run = |args: &[&str]| {
            assert!(
                std::process::Command::new("git")
                    .args(args)
                    .current_dir(repo.path())
                    .output()
                    .unwrap()
                    .status
                    .success()
            );
        };
        run(&["init", "-q"]);
        run(&["symbolic-ref", "HEAD", "refs/heads/selected-preview"]);
        std::fs::write(repo.path().join("selected-file"), "pending change").unwrap();
        let mut data = InfoWidgetData::default();
        hydrate_workspace(
            &mut data,
            &WorkspaceTarget {
                dir: Some(repo.path().to_string_lossy().into_owned()),
            },
        );
        assert!(data.has_data_for(crate::tui::info_widget::WidgetKind::GitStatus));
        let footer = crate::tui::ui::input_ui::preview_overscroll_line(&data, 160).to_string();
        assert!(footer.contains("selected-preview"), "{footer}");
        let git = data.git_info.unwrap();
        assert_eq!(git.branch, "selected-preview");
        assert_eq!(git.untracked, 1);
        assert_eq!(git.repo_root.as_deref(), Some(repo.path()));
    }

    #[test]
    fn preview_workspace_missing_directory_never_falls_back_to_cwd() {
        let mut data = InfoWidgetData::default();
        hydrate_workspace(&mut data, &WorkspaceTarget { dir: None });
        assert!(data.git_info.is_none());
        hydrate_workspace(
            &mut data,
            &WorkspaceTarget {
                dir: Some("/nonexistent-jcode-preview-dir".into()),
            },
        );
        assert!(data.git_info.is_none());
    }
}
