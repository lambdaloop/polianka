use super::{App, DisplayMessage, run_interactive_editor};
use crate::config::ExtensionConfig;
use crate::tui::{InlineInteractiveState, PickerAction, PickerEntry, PickerKind, PickerOption};
use serde::Deserialize;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// How long an extension's `list` command may run before the picker opens without rows.
const LIST_TIMEOUT: Duration = Duration::from_secs(2);

/// Built-in extension: `/topic`, active only when this executable is on PATH.
const DEFAULT_EXTENSION_EXEC: &str = "pjcode";

/// One picker row printed by an extension's `list` command.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub(crate) struct ExtensionRow {
    pub name: String,
    pub label: String,
    pub detail: String,
    pub cwd: String,
}

fn exec_on_path(exec: &str, path: Option<&std::ffi::OsStr>) -> bool {
    if Path::new(exec).is_absolute() {
        return Path::new(exec).is_file();
    }
    path.is_some_and(|p| std::env::split_paths(p).any(|d| d.join(exec).is_file()))
}

/// The default extension, or `None` when its executable is not on PATH.
fn default_extension(path: Option<&std::ffi::OsStr>) -> Option<ExtensionConfig> {
    exec_on_path(DEFAULT_EXTENSION_EXEC, path).then(|| ExtensionConfig {
        command: "topic".into(),
        help: "Open a topic manager: /topic [name] (picker if omitted)".into(),
        exec: DEFAULT_EXTENSION_EXEC.into(),
        list: vec!["topics".into(), "--json".into()],
        open: vec!["{name}".into()],
        env: Default::default(),
    })
}

/// Configured extensions plus the default one unless the config already defines its command.
fn resolve_extensions(
    configured: &[ExtensionConfig],
    path: Option<&std::ffi::OsStr>,
) -> Vec<ExtensionConfig> {
    let mut out: Vec<ExtensionConfig> = Vec::new();
    for ext in configured {
        let command = ext.command.trim_start_matches('/');
        if !command.is_empty() && !ext.exec.is_empty() && !out.iter().any(|e| e.command == command)
        {
            let mut ext = ext.clone();
            ext.command = command.to_string();
            out.push(ext);
        }
    }
    if let Some(default) = default_extension(path)
        && !out.iter().any(|e| e.command == default.command)
    {
        out.push(default);
    }
    out
}

fn extensions() -> &'static [ExtensionConfig] {
    static EXTENSIONS: OnceLock<Vec<ExtensionConfig>> = OnceLock::new();
    EXTENSIONS.get_or_init(|| {
        resolve_extensions(
            &crate::config::config().extensions,
            std::env::var_os("PATH").as_deref(),
        )
    })
}

/// `(name, help)` pairs for the slash-command registry, with the leading `/`.
pub(crate) fn extension_command_entries() -> &'static [(&'static str, &'static str)] {
    static ENTRIES: OnceLock<Vec<(&'static str, &'static str)>> = OnceLock::new();
    ENTRIES.get_or_init(|| {
        extensions()
            .iter()
            .map(|ext| {
                let name: &'static str = Box::leak(format!("/{}", ext.command).into_boxed_str());
                let help: &'static str = Box::leak(ext.help.clone().into_boxed_str());
                (name, help)
            })
            .collect()
    })
}

fn stderr_log(ext: &ExtensionConfig) -> Result<(PathBuf, std::fs::File), String> {
    let path = crate::storage::jcode_dir()
        .map_err(|err| format!("Could not locate the log directory: {err}"))?
        .join("logs")
        .join(format!("ext-{}.log", ext.command));
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .map_err(|e| format!("Could not open {}: {e}", path.display()))?;
    Ok((path, file))
}

fn base_command(ext: &ExtensionConfig, args: &[String], cwd: &Path) -> Command {
    let mut command = Command::new(&ext.exec);
    command.args(args).current_dir(cwd).envs(&ext.env);
    if let Ok(exe) = std::env::current_exe() {
        command.env("JCODE_BIN", exe);
    }
    command
}

/// Expand the `open` template: an element equal to `{name}` becomes the typed
/// words, other elements get a textual replacement.
fn open_args(ext: &ExtensionConfig, name: &str) -> Vec<String> {
    let mut args = Vec::new();
    for item in &ext.open {
        if item == "{name}" {
            if name.starts_with("--") {
                args.extend(name.split_whitespace().map(str::to_string));
            } else if !name.is_empty() {
                args.push(name.to_string());
            }
        } else {
            args.push(item.replace("{name}", name));
        }
    }
    args
}

/// Run the extension's `list` command with a timeout. Any failure yields no rows.
fn fetch_rows(ext: &ExtensionConfig, cwd: &Path, timeout: Duration) -> Vec<ExtensionRow> {
    if ext.list.is_empty() {
        return Vec::new();
    }
    let mut command = base_command(ext, &ext.list, cwd);
    command.stdin(Stdio::null()).stdout(Stdio::piped());
    match stderr_log(ext) {
        Ok((_, log)) => command.stderr(Stdio::from(log)),
        Err(_) => command.stderr(Stdio::null()),
    };
    let Ok(mut child) = command.spawn() else {
        return Vec::new();
    };
    let Some(mut stdout) = child.stdout.take() else {
        return Vec::new();
    };
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = std::io::Read::take(&mut stdout, 16 << 20).read_to_end(&mut buf);
        buf
    });
    let deadline = Instant::now() + timeout;
    let ok = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.success(),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break false;
            }
        }
    };
    if !ok {
        // A killed script's grandchildren may keep the pipe open: never join.
        return Vec::new();
    }
    let bytes = reader.join().unwrap_or_default();
    serde_json::from_slice(&bytes).unwrap_or_default()
}

fn picker_entries(ext: &ExtensionConfig, rows: &[ExtensionRow], cwd: &Path) -> Vec<PickerEntry> {
    let entry = |name: String,
                 label: String,
                 detail: String,
                 cwd_text: String,
                 row: Option<(String, Option<PathBuf>)>| {
        let (name_arg, row_cwd) = row.unzip();
        PickerEntry {
            name,
            options: vec![PickerOption {
                provider: label,
                api_method: detail,
                available: true,
                detail: cwd_text,
                estimated_reference_cost_micros: None,
            }],
            action: PickerAction::External {
                ext: ext.command.clone(),
                name: name_arg,
                cwd: row_cwd.flatten(),
            },
            selected_option: 0,
            is_current: false,
            is_default: false,
            is_favorite: false,
            recommended: false,
            recommendation_rank: usize::MAX,
            usage_score: 0,
            old: false,
            created_date: None,
            effort: None,
        }
    };
    let mut entries: Vec<PickerEntry> = rows
        .iter()
        .filter(|r| !r.name.is_empty())
        .map(|r| {
            let row_cwd = (!r.cwd.is_empty()).then(|| PathBuf::from(&r.cwd));
            entry(
                r.name.clone(),
                r.label.clone(),
                r.detail.clone(),
                if r.cwd.is_empty() {
                    cwd.display().to_string()
                } else {
                    r.cwd.clone()
                },
                Some((r.name.clone(), row_cwd)),
            )
        })
        .collect();
    entries.push(entry(
        "Type a name…".into(),
        "new".into(),
        String::new(),
        cwd.display().to_string(),
        None,
    ));
    entries
}

impl App {
    pub(in crate::tui::app) fn select_extension(
        &mut self,
        ext: String,
        name: Option<String>,
        cwd: Option<PathBuf>,
    ) {
        self.inline_interactive_state = None;
        let Some(ext) = extensions().iter().find(|e| e.command == ext) else {
            return;
        };
        if let Some(name) = name {
            let cwd = cwd.unwrap_or_else(|| session_cwd(self).unwrap_or_default());
            launch_extension(self, ext, &name, &cwd);
        } else {
            self.input = format!("/{} ", ext.command);
            self.cursor_pos = self.input.len();
            self.push_display_message(DisplayMessage::system(format!(
                "Type a name after /{} and press Enter.",
                ext.command
            )));
        }
    }
}

fn session_cwd(app: &App) -> std::io::Result<PathBuf> {
    app.session
        .working_dir
        .as_deref()
        .map(PathBuf::from)
        .map(Ok)
        .unwrap_or_else(std::env::current_dir)
}

fn launch_extension(app: &mut App, ext: &ExtensionConfig, name: &str, cwd: &Path) {
    let result = (|| -> Result<(), String> {
        let mut command = base_command(ext, &open_args(ext, name), cwd);
        let (log_path, log) = stderr_log(ext)?;
        // stdout belongs to the nested TUI, so diagnostics must never inherit the terminal's stderr.
        command.stderr(Stdio::from(log));
        let status = run_interactive_editor(&mut command);
        app.force_full_redraw = true;
        match status {
            Ok(status) if status.success() => Ok(()),
            Ok(status) => Err(format!(
                "/{} exited with {status}. Diagnostics: {}",
                ext.command,
                log_path.display()
            )),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Err(format!(
                "Could not find {:?} for /{}. Install it or fix [[extensions]] in config.",
                ext.exec, ext.command
            )),
            Err(err) => Err(format!("Could not run /{}: {err}", ext.command)),
        }
    })();
    if let Err(err) = result {
        app.push_display_message(DisplayMessage::error(err));
    }
}

pub(in crate::tui::app) fn handle_extension_command(app: &mut App, input: &str) -> bool {
    let mut words = input.splitn(2, char::is_whitespace);
    let Some(ext) = words
        .next()
        .and_then(|w| w.strip_prefix('/'))
        .and_then(|name| extensions().iter().find(|e| e.command == name))
    else {
        return false;
    };
    let cwd = match session_cwd(app) {
        Ok(cwd) => cwd,
        Err(e) => {
            app.push_display_message(DisplayMessage::error(e.to_string()));
            return true;
        }
    };
    let arg = words.next().unwrap_or_default().trim();
    if arg.is_empty() {
        let entries = picker_entries(ext, &fetch_rows(ext, &cwd, LIST_TIMEOUT), &cwd);
        app.inline_view_state = None;
        app.inline_interactive_state = Some(InlineInteractiveState {
            kind: PickerKind::External,
            filtered: (0..entries.len()).collect(),
            entries,
            selected: 0,
            column: 0,
            filter: String::new(),
            preview: false,
        });
        app.input.clear();
        app.cursor_pos = 0;
    } else {
        launch_extension(app, ext, arg, &cwd);
    }
    true
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn script(dir: &Path, body: &str) -> ExtensionConfig {
        let path = dir.join("fake-ext");
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        ExtensionConfig {
            command: "demo".into(),
            help: "Demo".into(),
            exec: path.display().to_string(),
            list: vec!["list".into()],
            open: vec!["open".into(), "{name}".into()],
            env: Default::default(),
        }
    }

    #[test]
    fn list_rows_parse_and_picker_gets_type_a_name_row() {
        let dir = tempfile::tempdir().unwrap();
        let ext = script(
            dir.path(),
            r#"echo '[{"name":"a","label":"L","detail":"D","cwd":"/tmp"},{"name":"b"}]'"#,
        );
        let rows = fetch_rows(&ext, dir.path(), LIST_TIMEOUT);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].label, "L");
        let entries = picker_entries(&ext, &rows, dir.path());
        assert_eq!(entries.len(), 3);
        assert!(matches!(
            &entries[0].action,
            PickerAction::External { name: Some(n), cwd: Some(_), .. } if n == "a"
        ));
        assert!(matches!(
            entries[2].action,
            PickerAction::External { name: None, .. }
        ));
    }

    #[test]
    fn list_timeout_and_garbage_and_failure_yield_no_rows() {
        let dir = tempfile::tempdir().unwrap();
        let slow = script(dir.path(), "sleep 10");
        let start = Instant::now();
        assert!(fetch_rows(&slow, dir.path(), Duration::from_millis(300)).is_empty());
        assert!(start.elapsed() < Duration::from_secs(5));
        let garbage = script(dir.path(), "echo not json");
        assert!(fetch_rows(&garbage, dir.path(), LIST_TIMEOUT).is_empty());
        let failing = script(dir.path(), "echo '[{\"name\":\"a\"}]'; exit 3");
        assert!(fetch_rows(&failing, dir.path(), LIST_TIMEOUT).is_empty());
        let mut missing = failing.clone();
        missing.exec = "/nonexistent/ext".into();
        assert!(fetch_rows(&missing, dir.path(), LIST_TIMEOUT).is_empty());
    }

    #[test]
    fn extension_receives_jcode_bin_and_extra_env_and_typed_name() {
        let dir = tempfile::tempdir().unwrap();
        let out = dir.path().join("out.txt");
        let mut ext = script(
            dir.path(),
            &format!("echo \"$@|$JCODE_BIN|$EXTRA\" > {}", out.display()),
        );
        ext.env.insert("EXTRA".into(), "x".into());
        let mut command = base_command(&ext, &open_args(&ext, "my-name"), dir.path());
        assert!(command.status().unwrap().success());
        let text = std::fs::read_to_string(out).unwrap();
        let (args, rest) = text.split_once('|').unwrap();
        assert_eq!(args, "open my-name");
        assert!(rest.trim_end().ends_with("|x"));
        assert!(!rest.starts_with('|'), "JCODE_BIN must be set");
    }

    #[test]
    fn open_template_splits_flag_style_input_only() {
        let ext = ExtensionConfig {
            open: vec!["{name}".into()],
            ..Default::default()
        };
        assert_eq!(open_args(&ext, "--new foo"), ["--new", "foo"]);
        assert_eq!(open_args(&ext, "two words"), ["two words"]);
    }

    #[test]
    fn default_extension_needs_the_executable_on_path_and_config_overrides_it() {
        let dir = tempfile::tempdir().unwrap();
        let path = std::env::join_paths([dir.path()]).unwrap();
        assert!(resolve_extensions(&[], Some(&path)).is_empty());
        std::fs::write(dir.path().join(DEFAULT_EXTENSION_EXEC), "").unwrap();
        let found = resolve_extensions(&[], Some(&path));
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].command, "topic");
        let custom = ExtensionConfig {
            command: "/topic".into(),
            exec: "mine".into(),
            ..Default::default()
        };
        let found = resolve_extensions(&[custom], Some(&path));
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].exec, "mine");
    }

    /// The `(name, help)` lines the slash-command registry would show.
    fn help_lines(exts: &[ExtensionConfig]) -> Vec<String> {
        exts.iter()
            .map(|e| format!("/{} - {}", e.command, e.help))
            .collect()
    }

    #[test]
    fn help_snapshot_lists_extension_only_when_available() {
        let dir = tempfile::tempdir().unwrap();
        let path = std::env::join_paths([dir.path()]).unwrap();
        assert!(help_lines(&resolve_extensions(&[], Some(&path))).is_empty());
        std::fs::write(dir.path().join(DEFAULT_EXTENSION_EXEC), "").unwrap();
        assert_eq!(
            help_lines(&resolve_extensions(&[], Some(&path))),
            vec!["/topic - Open a topic manager: /topic [name] (picker if omitted)"]
        );
        let custom = ExtensionConfig {
            command: "/review".into(),
            help: "Review things".into(),
            exec: "mine".into(),
            ..Default::default()
        };
        assert_eq!(
            help_lines(&resolve_extensions(&[custom], Some(&path))),
            vec![
                "/review - Review things",
                "/topic - Open a topic manager: /topic [name] (picker if omitted)"
            ]
        );
    }
}
