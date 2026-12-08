//! Notification dispatcher for ambient mode.
//!
//! Sends notifications via:
//! - ntfy.sh (push notifications to phone)
//! - Desktop notifications (notify-send)
//! - Message channels (Discord)
//!
//! All sends are fire-and-forget: errors are logged, never block.

use crate::config::{SafetyConfig, config};
use crate::logging;
use crate::safety::AmbientTranscript;

/// Stable schema version for files handed to the bundled macOS notification
/// broker. The broker ignores payloads with a newer schema instead of guessing
/// at their meaning.
pub const MACOS_NOTIFICATION_SCHEMA_VERSION: u32 = 1;

/// The terminal route attached to a macOS turn notification.
///
/// `tty` is the strongest identifier available across Terminal.app and iTerm2:
/// both expose it in their AppleScript dictionaries, so a notification click
/// can select the exact originating tab/session. Ghostty currently exposes no
/// supported per-surface activation API, so its route intentionally degrades to
/// activating the application.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MacosTerminalKind {
    AppleTerminal,
    Iterm2,
    Ghostty,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct MacosNotificationOrigin {
    pub terminal: MacosTerminalKind,
    pub bundle_id: Option<String>,
    pub tty: Option<String>,
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct MacosNotificationEnvelope {
    pub schema_version: u32,
    pub notification_id: String,
    pub title: String,
    pub subtitle: Option<String>,
    pub body: String,
    pub sound: Option<String>,
    pub origin: MacosNotificationOrigin,
}

/// Notification priority levels (maps to ntfy priority header).
#[derive(Debug, Clone, Copy)]
pub enum Priority {
    /// Routine cycle summaries
    Default,
    /// Permission requests, errors
    High,
    /// Critical safety issues
    Urgent,
}

impl Priority {
    fn ntfy_value(self) -> &'static str {
        match self {
            Priority::Default => "3",
            Priority::High => "4",
            Priority::Urgent => "5",
        }
    }

    fn ntfy_tags(self) -> &'static str {
        match self {
            Priority::Default => "robot",
            Priority::High => "warning",
            Priority::Urgent => "rotating_light",
        }
    }
}

/// Dispatcher that sends notifications through all configured channels.
#[derive(Clone)]
pub struct NotificationDispatcher {
    client: reqwest::Client,
    config: SafetyConfig,
    channels: crate::channel::ChannelRegistry,
}

impl Default for NotificationDispatcher {
    fn default() -> Self {
        Self::new()
    }
}

impl NotificationDispatcher {
    pub fn new() -> Self {
        let cfg = config().safety.clone();
        Self {
            client: crate::provider::shared_http_client(),
            channels: crate::channel::ChannelRegistry::from_config(&cfg),
            config: cfg,
        }
    }

    #[cfg(test)]
    pub fn from_config(config: SafetyConfig) -> Self {
        Self {
            client: crate::provider::shared_http_client(),
            channels: crate::channel::ChannelRegistry::from_config(&config),
            config,
        }
    }

    /// Send a cycle summary notification (after ambient cycle completes).
    pub fn dispatch_cycle_summary(&self, transcript: &AmbientTranscript) {
        let title = format!(
            "Ambient cycle: {} memories, {} compactions",
            transcript.memories_modified, transcript.compactions
        );
        let safe_body = format_cycle_body_safe(transcript);
        let detailed_body = format_cycle_body_detailed(transcript);

        let priority = if transcript.pending_permissions > 0 {
            Priority::High
        } else {
            Priority::Default
        };

        self.send_all(
            &title,
            &safe_body,
            &detailed_body,
            priority,
        );
    }

    /// Send a permission request notification (high priority).
    pub fn dispatch_permission_request(&self, action: &str, description: &str, request_id: &str) {
        let title = format!("jcode: permission needed ({})", action);
        let safe_body = "An ambient action needs your approval. Open jcode to review.".to_string();
        let detailed_body = format!(
            "Action: {}\n{}\n\nRequest ID: {}\nReview in jcode to approve or deny.",
            action, description, request_id
        );

        self.send_all(&title, &safe_body, &detailed_body, Priority::High);
    }

    /// Send through all configured channels (fire-and-forget).
    ///
    /// `safe_body` is sanitized (no secrets): used for ntfy (potentially public).
    /// `detailed_body` includes full info: used for desktop and message channels (private).
    fn send_all(&self, title: &str, safe_body: &str, detailed_body: &str, priority: Priority) {
        // Guard: only dispatch if inside a tokio runtime
        if tokio::runtime::Handle::try_current().is_err() {
            logging::info("Notification skipped: no tokio runtime");
            return;
        }

        // ntfy.sh — uses SAFE body (may be publicly readable)
        if let Some(ref topic) = self.config.ntfy_topic {
            let client = self.client.clone();
            let url = format!("{}/{}", self.config.ntfy_server, topic);
            let title = title.to_string();
            let body = safe_body.to_string();
            tokio::spawn(async move {
                if let Err(e) = send_ntfy(&client, &url, &title, &body, priority).await {
                    logging::error(&format!("ntfy notification failed: {}", e));
                }
            });
        }

        // Desktop notification — uses DETAILED body (local machine, private)
        if self.config.desktop_notifications {
            let title = title.to_string();
            let body = detailed_body.to_string();
            let urgency = match priority {
                Priority::Default => "normal",
                Priority::High | Priority::Urgent => "critical",
            };
            tokio::spawn(async move {
                send_desktop(&title, &body, urgency);
            });
        }

        // Message channels (Discord) — uses DETAILED body
        let channel_text = format!("*{}*\n\n{}", title, detailed_body);
        self.channels.send_all(&channel_text);
    }
}

// ---------------------------------------------------------------------------
// ntfy.sh
// ---------------------------------------------------------------------------

async fn send_ntfy(
    client: &reqwest::Client,
    url: &str,
    title: &str,
    body: &str,
    priority: Priority,
) -> anyhow::Result<()> {
    let resp = client
        .post(url)
        .header("Title", title)
        .header("Priority", priority.ntfy_value())
        .header("Tags", priority.ntfy_tags())
        .body(body.to_string())
        .send()
        .await?;

    if !resp.status().is_success() {
        let status = resp.status();
        let text = resp.text().await.unwrap_or_default();
        anyhow::bail!("ntfy returned {}: {}", status, text);
    }

    logging::info(&format!("ntfy notification sent: {}", title));
    Ok(())
}

// ---------------------------------------------------------------------------
// Desktop (cross-platform, fire-and-forget)
// ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
const MACOS_NOTIFICATION_BROKER_APP_NAME: &str = "Jcode Notifications.app";
#[cfg(target_os = "macos")]
const MACOS_NOTIFICATION_BROKER_EXECUTABLE: &str = "jcode-notification-broker";

impl MacosNotificationOrigin {
    /// Capture the terminal route for the local client which owns this process.
    pub fn detect() -> Self {
        let tty = controlling_tty();
        Self::from_values(
            &std::env::var("TERM_PROGRAM").unwrap_or_default(),
            &std::env::var("TERM").unwrap_or_default(),
            tty.as_deref(),
            std::env::var("TERM_SESSION_ID").ok().as_deref(),
            std::env::var("ITERM_SESSION_ID").ok().as_deref(),
            std::env::var("GHOSTTY_RESOURCES_DIR").is_ok()
                || std::env::var("GHOSTTY_BIN_DIR").is_ok(),
        )
    }

    fn from_values(
        term_program: &str,
        term: &str,
        tty: Option<&str>,
        term_session_id: Option<&str>,
        iterm_session_id: Option<&str>,
        has_ghostty_env: bool,
    ) -> Self {
        let term_program_lower = term_program.to_ascii_lowercase();
        let term_lower = term.to_ascii_lowercase();
        let (terminal, bundle_id, session_id) =
            if term_program_lower == "iterm.app" || iterm_session_id.is_some() {
                (
                    MacosTerminalKind::Iterm2,
                    Some("com.googlecode.iterm2".to_string()),
                    iterm_session_id,
                )
            } else if term_program_lower == "apple_terminal" {
                (
                    MacosTerminalKind::AppleTerminal,
                    Some("com.apple.Terminal".to_string()),
                    term_session_id,
                )
            } else if has_ghostty_env
                || term_program_lower == "ghostty"
                || term_lower.contains("ghostty")
            {
                (
                    MacosTerminalKind::Ghostty,
                    Some("com.mitchellh.ghostty".to_string()),
                    term_session_id,
                )
            } else {
                (MacosTerminalKind::Unknown, None, term_session_id)
            };

        Self {
            terminal,
            bundle_id,
            tty: tty.filter(|value| valid_tty(value)).map(str::to_string),
            session_id: session_id
                .filter(|value| valid_route_identifier(value))
                .map(str::to_string),
        }
    }
}

fn valid_tty(value: &str) -> bool {
    value.starts_with("/dev/tty")
        && value.len() <= 128
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b'_' | b'-'))
}

fn valid_route_identifier(value: &str) -> bool {
    !value.is_empty() && value.len() <= 512 && !value.chars().any(char::is_control)
}

#[cfg(unix)]
fn controlling_tty() -> Option<String> {
    use std::os::fd::AsRawFd;

    let fd = std::io::stdin().as_raw_fd();
    let mut buffer = vec![0 as libc::c_char; 1024];
    // SAFETY: `buffer` is valid and writable for its full length and `fd` is a
    // live descriptor. `ttyname_r` writes a NUL-terminated string on success.
    let result = unsafe { libc::ttyname_r(fd, buffer.as_mut_ptr(), buffer.len()) };
    if result != 0 {
        return None;
    }
    // SAFETY: successful `ttyname_r` guarantees a NUL terminator in `buffer`.
    let value = unsafe { std::ffi::CStr::from_ptr(buffer.as_ptr()) };
    value.to_str().ok().map(str::to_string)
}

#[cfg(not(unix))]
fn controlling_tty() -> Option<String> {
    None
}

#[cfg(target_os = "macos")]
fn macos_notification_broker_app_path() -> Option<std::path::PathBuf> {
    if let Some(path) = std::env::var_os("JCODE_MACOS_NOTIFICATION_BROKER_APP") {
        return Some(path.into());
    }
    let home = dirs::home_dir()?;
    // Current location: hidden beside the inbox so Spotlight and Launchpad do
    // not list the faceless helper as a second "Jcode" app. Older CLIs
    // published it in ~/Applications; keep using that copy until the next
    // interactive launch migrates it.
    let current = home
        .join(".jcode")
        .join("notifications")
        .join("macos")
        .join(MACOS_NOTIFICATION_BROKER_APP_NAME);
    if current.is_dir() {
        return Some(current);
    }
    let legacy = home
        .join("Applications")
        .join(MACOS_NOTIFICATION_BROKER_APP_NAME);
    Some(if legacy.is_dir() { legacy } else { current })
}

/// The durable inbox consumed by the bundled macOS broker.
pub fn macos_notification_inbox_dir() -> Option<std::path::PathBuf> {
    if let Some(path) = std::env::var_os("JCODE_MACOS_NOTIFICATION_INBOX") {
        return Some(path.into());
    }
    dirs::home_dir().map(|home| {
        home.join(".jcode")
            .join("notifications")
            .join("macos")
            .join("inbox")
    })
}

/// Queue a turn notification for the bundled LSUIElement broker and wake it.
/// Returns false when the helper is unavailable so the caller can use its
/// terminal-native or `osascript` fallback.
pub fn send_macos_turn_notification(
    title: &str,
    subtitle: Option<&str>,
    body: &str,
    sound: Option<&str>,
) -> bool {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (title, subtitle, body, sound);
        false
    }

    #[cfg(target_os = "macos")]
    {
        let Some(app_path) = macos_notification_broker_app_path() else {
            return false;
        };
        let executable = app_path
            .join("Contents")
            .join("MacOS")
            .join(MACOS_NOTIFICATION_BROKER_EXECUTABLE);
        if !app_path.is_dir() || !executable.is_file() {
            return false;
        }

        let id = next_macos_notification_id();
        let envelope = MacosNotificationEnvelope {
            schema_version: MACOS_NOTIFICATION_SCHEMA_VERSION,
            notification_id: id.clone(),
            title: title.to_string(),
            subtitle: subtitle
                .filter(|value| !value.trim().is_empty())
                .map(str::to_string),
            body: body.to_string(),
            sound: sound
                .filter(|value| !value.trim().is_empty())
                .map(str::to_string),
            origin: MacosNotificationOrigin::detect(),
        };
        let queued_path = match enqueue_macos_notification(&envelope) {
            Ok(path) => path,
            Err(error) => {
                logging::warn(&format!("failed to queue macOS notification: {error}"));
                return false;
            }
        };

        match std::process::Command::new("/usr/bin/open")
            .arg("-gj")
            .arg(&app_path)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        {
            Ok(child) => {
                reap_notification_child(child);
                true
            }
            Err(error) => {
                // The caller will send a fallback, so remove this payload rather
                // than deliver a duplicate after a later successful launch.
                let _ = std::fs::remove_file(queued_path);
                logging::warn(&format!(
                    "failed to launch macOS notification broker: {error}"
                ));
                false
            }
        }
    }
}

#[cfg(target_os = "macos")]
fn next_macos_notification_id() -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    format!(
        "jcode-turn-{timestamp}-{}-{}",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    )
}

#[cfg(target_os = "macos")]
fn enqueue_macos_notification(
    envelope: &MacosNotificationEnvelope,
) -> anyhow::Result<std::path::PathBuf> {
    use std::io::Write as _;

    let inbox = macos_notification_inbox_dir()
        .ok_or_else(|| anyhow::anyhow!("could not determine notification inbox"))?;
    std::fs::create_dir_all(&inbox)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&inbox, std::fs::Permissions::from_mode(0o700))?;
    }

    let final_path = inbox.join(format!("{}.json", envelope.notification_id));
    let temporary_path = inbox.join(format!(".{}.tmp", envelope.notification_id));
    let bytes = serde_json::to_vec(envelope)?;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temporary_path)?;
    file.write_all(&bytes)?;
    file.sync_all()?;
    std::fs::rename(&temporary_path, &final_path)?;
    Ok(final_path)
}

fn reap_notification_child(mut child: std::process::Child) {
    let _ = std::thread::Builder::new()
        .name("jcode-notification-child".to_string())
        .spawn(move || {
            let _ = child.wait();
        });
}

/// Build the process invocation used when a broker notification is clicked.
/// Kept pure so routing and escaping are fully testable on non-macOS builders.
pub fn macos_notification_activation_command(
    origin: &MacosNotificationOrigin,
) -> Option<(String, Vec<String>)> {
    fn applescript_string(value: &str) -> String {
        value.replace('\\', "\\\\").replace('"', "\\\"")
    }

    match origin.terminal {
        MacosTerminalKind::AppleTerminal => {
            let tty = origin.tty.as_deref().filter(|value| valid_tty(value));
            let script = if let Some(tty) = tty {
                format!(
                    "tell application \"Terminal\"\nrepeat with w in windows\nrepeat with t in tabs of w\nif tty of t is \"{}\" then\nset selected tab of w to t\nset frontmost of w to true\nactivate\nreturn\nend if\nend repeat\nend repeat\nactivate\nend tell",
                    applescript_string(tty)
                )
            } else {
                "tell application \"Terminal\" to activate".to_string()
            };
            Some((
                "/usr/bin/osascript".to_string(),
                vec!["-e".to_string(), script],
            ))
        }
        MacosTerminalKind::Iterm2 => {
            let tty = origin.tty.as_deref().filter(|value| valid_tty(value));
            let script = if let Some(tty) = tty {
                format!(
                    "tell application \"iTerm2\"\nrepeat with w in windows\nrepeat with t in tabs of w\nrepeat with s in sessions of t\nif tty of s is \"{}\" then\nselect s\nselect t\nactivate\nreturn\nend if\nend repeat\nend repeat\nend repeat\nactivate\nend tell",
                    applescript_string(tty)
                )
            } else {
                "tell application \"iTerm2\" to activate".to_string()
            };
            Some((
                "/usr/bin/osascript".to_string(),
                vec!["-e".to_string(), script],
            ))
        }
        MacosTerminalKind::Ghostty => Some((
            "/usr/bin/open".to_string(),
            vec![
                "-b".to_string(),
                origin
                    .bundle_id
                    .as_deref()
                    .filter(|value| *value == "com.mitchellh.ghostty")
                    .unwrap_or("com.mitchellh.ghostty")
                    .to_string(),
            ],
        )),
        MacosTerminalKind::Unknown => origin.bundle_id.as_deref().and_then(|bundle_id| {
            let safe = bundle_id.len() <= 255
                && bundle_id
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'-' | b'_'));
            safe.then(|| {
                (
                    "/usr/bin/open".to_string(),
                    vec!["-b".to_string(), bundle_id.to_string()],
                )
            })
        }),
    }
}

/// Activate the recorded terminal route without blocking the notification
/// delegate's main run loop.
pub fn activate_macos_notification_origin(origin: &MacosNotificationOrigin) {
    let Some((program, args)) = macos_notification_activation_command(origin) else {
        return;
    };
    if let Ok(child) = std::process::Command::new(program)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
    {
        reap_notification_child(child);
    }
}

/// Send a local desktop notification without blocking.
///
/// Uses Notification Center via `osascript` on macOS and `notify-send` on
/// Linux. The child process is reaped on a background thread; failures are
/// ignored (a missing notifier is not an error).
pub fn send_desktop_notification(title: &str, body: &str) {
    send_desktop_notification_rich(title, None, body, None);
}

/// Escape a string for embedding in an AppleScript double-quoted literal.
#[cfg(target_os = "macos")]
fn applescript_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => {}
            _ => out.push(ch),
        }
    }
    out
}

/// Build the AppleScript that posts a Notification Center banner.
///
/// When `bundle_id` is set the `display notification` is wrapped in a
/// `tell application id` block so macOS attributes the banner to that app.
/// Clicking the banner then activates the terminal hosting the jcode session
/// instead of Script Editor, which owns bare `osascript` notifications.
#[cfg(target_os = "macos")]
fn build_macos_notification_script(
    title: &str,
    subtitle: Option<&str>,
    body: &str,
    sound: Option<&str>,
    bundle_id: Option<&str>,
) -> String {
    let mut script = format!(
        "display notification \"{}\" with title \"{}\"",
        applescript_escape(body),
        applescript_escape(title)
    );
    if let Some(subtitle) = subtitle.filter(|s| !s.trim().is_empty()) {
        script.push_str(&format!(" subtitle \"{}\"", applescript_escape(subtitle)));
    }
    if let Some(sound) = sound.filter(|s| !s.trim().is_empty()) {
        script.push_str(&format!(" sound name \"{}\"", applescript_escape(sound)));
    }
    match bundle_id.filter(|id| !id.trim().is_empty()) {
        Some(bundle_id) => format!(
            "tell application id \"{}\" to {}",
            applescript_escape(bundle_id),
            script
        ),
        None => script,
    }
}

/// Map a terminal key from the terminal detector to its macOS bundle id.
#[cfg(target_os = "macos")]
fn macos_terminal_bundle_id(terminal: &str) -> Option<&'static str> {
    Some(match terminal {
        "handterm" => "com.jcode.handterm",
        "ghostty" => "com.mitchellh.ghostty",
        "kitty" => "net.kovidgoyal.kitty",
        "wezterm" => "com.github.wez.wezterm",
        "alacritty" => "org.alacritty",
        "iterm2" => "com.googlecode.iterm2",
        "terminal" => "com.apple.Terminal",
        _ => return None,
    })
}

/// Bundle identifier of the terminal app hosting this jcode process, if it can
/// be identified. Notifications posted via `tell application id "..."` are
/// attributed to that app, so clicking the banner activates the terminal
/// window with the session instead of Script Editor.
#[cfg(target_os = "macos")]
fn macos_host_terminal_bundle_id() -> Option<String> {
    use std::sync::OnceLock;
    static CACHE: OnceLock<Option<String>> = OnceLock::new();
    CACHE
        .get_or_init(|| {
            let launching = std::env::var_os("__CFBundleIdentifier");
            resolve_macos_host_terminal_bundle_id(
                launching.as_deref().and_then(std::ffi::OsStr::to_str),
                jcode_base::terminal_launch::detected_resume_terminal().as_deref(),
            )
        })
        .clone()
}

/// Resolve the host terminal bundle id from the launching app's bundle id
/// (`__CFBundleIdentifier`, exported by every GUI-launched process) with the
/// terminal detector as the fallback. Split out from env access so it is
/// directly unit-testable.
#[cfg(target_os = "macos")]
fn resolve_macos_host_terminal_bundle_id(
    launching_bundle_id: Option<&str>,
    detected_terminal: Option<&str>,
) -> Option<String> {
    // `osascript` run from a plain shell reports Script Editor's helper id,
    // which is exactly the attribution we are trying to avoid.
    if let Some(explicit) = launching_bundle_id
        .map(str::trim)
        .filter(|v| !v.is_empty() && *v != "com.apple.Terminal.osascript")
    {
        return Some(explicit.to_string());
    }
    detected_terminal
        .and_then(macos_terminal_bundle_id)
        .map(str::to_string)
}

/// Send a local desktop notification with optional macOS subtitle and sound.
///
/// `subtitle` renders as a second bold line on macOS (ignored elsewhere).
/// `sound` is a Notification Center sound name such as "Glass" or "Ping"
/// (macOS only). Both are best-effort; a missing notifier is not an error.
pub fn send_desktop_notification_rich(
    title: &str,
    subtitle: Option<&str>,
    body: &str,
    sound: Option<&str>,
) {
    #[cfg(target_os = "macos")]
    {
        let script = build_macos_notification_script(
            title,
            subtitle,
            body,
            sound,
            macos_host_terminal_bundle_id().as_deref(),
        );
        if let Ok(child) = std::process::Command::new("osascript")
            .arg("-e")
            .arg(script)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        {
            reap_notification_child(child);
        }
    }
    #[cfg(target_os = "linux")]
    {
        let _ = (subtitle, sound);
        if let Ok(child) = std::process::Command::new("notify-send")
            .arg("--app-name=jcode")
            .arg(title)
            .arg(body)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        {
            reap_notification_child(child);
        }
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (title, subtitle, body, sound);
    }
}

// ---------------------------------------------------------------------------
// Desktop (notify-send)
// ---------------------------------------------------------------------------

fn send_desktop(title: &str, body: &str, urgency: &str) {
    // On macOS notify-send does not exist; route through Notification Center.
    #[cfg(target_os = "macos")]
    {
        let _ = urgency;
        send_desktop_notification(title, body);
    }
    #[cfg(not(target_os = "macos"))]
    {
        let result = std::process::Command::new("notify-send")
            .arg("--app-name=jcode")
            .arg(format!("--urgency={}", urgency))
            .arg("--icon=dialog-information")
            .arg(title)
            .arg(body)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();

        match result {
            Ok(status) if status.success() => {
                logging::info(&format!("Desktop notification sent: {}", title));
            }
            Ok(status) => {
                logging::warn(&format!("notify-send exited with {}", status));
            }
            Err(e) => {
                // notify-send not available - not an error, just skip
                logging::info(&format!("notify-send unavailable: {}", e));
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Permission reply parsing (used by the message-channel reply loops)
// ---------------------------------------------------------------------------

/// First whitespace-separated word of `text` that starts with `req_`, lowercased.
pub fn extract_permission_id(text: &str) -> Option<String> {
    let lower = text.to_lowercase();
    for word in lower.split_whitespace() {
        if word.starts_with("req_") {
            return Some(word.to_string());
        }
    }
    None
}

/// Interpret a free-text reply as approve/deny. Ambiguous replies deny.
pub fn parse_permission_reply(text: &str) -> (bool, Option<String>) {
    let lower = text.to_lowercase();
    let first_line = lower.lines().next().unwrap_or("").trim();

    let approve_words = [
        "approve", "approved", "yes", "lgtm", "go ahead", "ok", "sure",
    ];
    let deny_words = ["deny", "denied", "no", "reject", "rejected", "stop", "nope"];

    let has_approve = approve_words.iter().any(|w| first_line.contains(w));
    let has_deny = deny_words.iter().any(|w| first_line.contains(w));
    let approved = has_approve && !has_deny;

    let message = if text.trim().len() > 20 {
        Some(text.trim().to_string())
    } else {
        None
    };

    (approved, message)
}

// ---------------------------------------------------------------------------
// Formatting helpers
// ---------------------------------------------------------------------------

/// Sanitized body for potentially public channels (ntfy.sh).
/// Only includes counts and status — no model-generated text.
fn format_cycle_body_safe(transcript: &AmbientTranscript) -> String {
    let mut lines = Vec::new();

    lines.push(format!("Status: {:?}", transcript.status));
    lines.push(format!(
        "Memories modified: {}",
        transcript.memories_modified
    ));
    lines.push(format!("Compactions: {}", transcript.compactions));

    if transcript.pending_permissions > 0 {
        lines.push(format!(
            "{} permission request(s) pending",
            transcript.pending_permissions
        ));
    }

    lines.push("Check jcode for full details.".to_string());
    lines.join("\n")
}

/// Full detailed body for private channels (desktop, message channels).
/// Includes the model-generated summary and provider info.
/// Output is markdown, shown as plain text on desktop.
fn format_cycle_body_detailed(transcript: &AmbientTranscript) -> String {
    let mut lines = Vec::new();

    if let Some(ref summary) = transcript.summary {
        lines.push("# Summary".to_string());
        lines.push(String::new());
        lines.push(summary.clone());
        lines.push(String::new());
    }

    lines.push("---".to_string());
    lines.push(String::new());
    lines.push(format!(
        "**Status:** {:?} · **Provider:** {} ({}) · **Memories:** {} · **Compactions:** {}",
        transcript.status,
        transcript.provider,
        transcript.model,
        transcript.memories_modified,
        transcript.compactions,
    ));

    if transcript.pending_permissions > 0 {
        lines.push(String::new());
        lines.push(format!(
            "**⚠ {} permission request(s) pending** — review in jcode",
            transcript.pending_permissions
        ));
    }

    // Include full conversation transcript if available
    if let Some(ref conversation) = transcript.conversation {
        lines.push(String::new());
        lines.push("---".to_string());
        lines.push(String::new());
        lines.push("# Full Transcript".to_string());
        lines.push(String::new());
        lines.push(conversation.clone());
    }

    lines.join("\n")
}

#[cfg(test)]
#[path = "notifications_tests.rs"]
mod tests;

#[cfg(all(test, target_os = "linux"))]
mod notification_process_tests {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../tests/support/notification_reaping.rs"
    ));
}
