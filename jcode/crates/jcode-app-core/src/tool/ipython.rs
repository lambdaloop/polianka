//! Persistent IPython kernel tool.
//!
//! Each session gets one long-lived Python process running
//! `ipython_driver.py`, a JSON line-protocol REPL built on
//! `IPython.core.interactiveshell`. Variables survive across calls. Cells are
//! interrupted (SIGINT) when they exceed their timeout. Kernel code may call
//! back into jcode tools (`swarm`, `jcode_tool`) through
//! the same channel, which the host serves with this session's registry.

use super::{Tool, ToolContext, ToolOutput, WeakRegistry};
use anyhow::{Context, Result, anyhow, bail};
use async_trait::async_trait;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex as StdMutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{Mutex, oneshot};

const DRIVER_PY: &str = include_str!("ipython_driver.py");
const HELPERS_PY: &str = include_str!("jcode_ipython_helpers.py");
const DEFAULT_TIMEOUT_SECS: u64 = 20;
const MAX_TIMEOUT_SECS: u64 = 3600;
const STARTUP_TIMEOUT: Duration = Duration::from_secs(300);
const INTERRUPT_GRACE: Duration = Duration::from_secs(3);
const MAX_OUTPUT_CHARS: usize = 30_000;
/// pi-ipython-subagents' default set, with polars in place of pandas.
/// Playwright is the Python package only; browsers are not installed.
pub(crate) const UV_DEFAULT_PACKAGES: &[&str] = &[
    "pillow",
    "numpy",
    "polars",
    "matplotlib",
    "playwright",
    "requests",
    "scipy",
    "tabulate",
    "pyyaml",
];
/// Changes the default uv package set: entries are added, `-name` drops one,
/// a leading `=` replaces the defaults, and `none` ships only ipykernel.
pub(crate) const KERNEL_PACKAGES_ENV: &str = "JCODE_IPYTHON_PACKAGES";
/// Tools kernel code may not call back into.
const FORBIDDEN_CALLBACK_TOOLS: &[&str] = &["ipython", "batch", "codemode"];

const DESCRIPTION: &str = "The tool for exploring, searching, running commands and \
multi-step work. Runs Python in a persistent IPython kernel: variables, imports and state persist \
across calls, so load once and reuse. Find files and code with the preloaded plain functions \
rg_files('*.py', 'src') and rg_search('pattern', 'src', glob='*.py') (bounded output, scoped to a \
known directory, never `/` or `~`; they are the expected way), and view files with \
read_lines('path', 40, 80). Do not run rg, grep, find, ls, cat, head or sed through subprocess or \
%%bash. Use `%%bash` or subprocess only for git, builds, tests and other programs. Cells are \
interrupted after 20s by default: set timeout_seconds for slower cells (git, cargo check, tests). \
Preloaded: show_image(path|fig|PIL|bytes) attaches an image to the result; \
swarm(action, **kwargs) calls the native swarm tool with its exact schema, e.g. \
swarm(\"spawn\", label=\"auth-review\", prompt=\"Review auth\") or swarm(\"await_members\", mode=\"all\"); \
recall(**kwargs) reads or searches transcript originals or inspects folds (read returns str, \
status/search return dict) and fold(**kwargs) folds, consolidates, unfolds or pins ranges (dict); \
jcode_tool(name, **args) or tools.<name>(**args) calls any tool; tools.list()/describe()/parallel([...]) \
inspect and fan out calls. sh(cmd) runs a shell command in its own process group. store[k]=v is a \
JSON session store shared with codemode; state() summarizes variables and reset_state() clears them. \
Put `%%kernel` on the first line to list environments, or `%%kernel pixi [-e ENV]`, \
`%%kernel uv [--with PKG ...] [--no-default-packages]`, `%%kernel python /path/to/python` to \
restart in another interpreter (state is discarded); code after the directive runs in the new kernel. \
Default env: $JCODE_IPYTHON_PYTHON, else the project's pixi env, else uv Python 3.11 with pillow, \
numpy, polars, matplotlib, playwright (no browsers), requests, scipy, tabulate, pyyaml. Do not pip \
install into the kernel.";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum KernelSpec {
    Python(PathBuf),
    Pixi {
        root: PathBuf,
        env: String,
    },
    Uv {
        extra: Vec<String>,
        no_defaults: bool,
    },
}

impl KernelSpec {
    fn describe(&self) -> String {
        match self {
            KernelSpec::Python(p) => format!("python {}", p.display()),
            KernelSpec::Pixi { root, env } => format!("pixi -e {env} ({})", root.display()),
            KernelSpec::Uv { extra, no_defaults } => {
                format!(
                    "uv python 3.11 with {}",
                    uv_packages(extra, *no_defaults).join(", ")
                )
            }
        }
    }
}

fn uv_packages(extra: &[String], no_defaults: bool) -> Vec<String> {
    let defaults = if no_defaults {
        Vec::new()
    } else {
        default_kernel_packages()
    };
    let mut pkgs = vec!["ipykernel".to_string()];
    merge_packages(&mut pkgs, defaults.iter().chain(extra));
    pkgs
}

fn default_kernel_packages() -> Vec<String> {
    resolve_kernel_packages(
        std::env::var(KERNEL_PACKAGES_ENV)
            .ok()
            .as_deref()
            .unwrap_or(""),
    )
}

/// Port of pi-ipython-subagents' `resolveKernelPackages`.
pub(crate) fn resolve_kernel_packages(setting: &str) -> Vec<String> {
    let mut replace = false;
    let mut added = Vec::new();
    let mut dropped = Vec::new();
    for raw in setting.split(|c: char| c == ',' || c.is_whitespace()) {
        let mut token = raw.trim();
        if let Some(rest) = token.strip_prefix('=') {
            replace = true;
            token = rest;
        }
        if token.is_empty() {
            continue;
        }
        if token.eq_ignore_ascii_case("none") {
            replace = true;
        } else if let Some(name) = token.strip_prefix('-') {
            dropped.push(requirement_name(name));
        } else {
            added.push(token.to_string());
        }
    }
    let mut pkgs = Vec::new();
    if !replace {
        merge_packages(
            &mut pkgs,
            UV_DEFAULT_PACKAGES
                .iter()
                .map(|s| s.to_string())
                .collect::<Vec<_>>()
                .iter(),
        );
    }
    merge_packages(&mut pkgs, added.iter());
    pkgs.retain(|spec| !dropped.contains(&requirement_name(spec)));
    pkgs
}

/// Later specs replace earlier ones with the same package name (`pandas<2`
/// replaces `pandas`).
fn merge_packages<'a>(pkgs: &mut Vec<String>, specs: impl Iterator<Item = &'a String>) {
    for spec in specs {
        let name = requirement_name(spec);
        match pkgs.iter().position(|p| requirement_name(p) == name) {
            Some(index) => pkgs[index] = spec.clone(),
            None => pkgs.push(spec.clone()),
        }
    }
}

fn requirement_name(spec: &str) -> String {
    spec.split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.'))
        .next()
        .unwrap_or("")
        .to_ascii_lowercase()
        .replace('_', "-")
}

/// Parsed `%%kernel` first-line directive.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum KernelDirective {
    List,
    Switch(KernelSpec),
}

pub(crate) fn find_pixi_env(start: &Path, env: &str) -> Option<PathBuf> {
    for dir in start.ancestors() {
        if dir.join("pixi.toml").exists() || dir.join(".pixi").is_dir() {
            let py = dir.join(".pixi/envs").join(env).join("bin/python");
            if py.exists() {
                return Some(dir.to_path_buf());
            }
        }
    }
    None
}

/// Split a cell into an optional directive and the remaining code.
pub(crate) fn parse_directive(code: &str, cwd: &Path) -> Result<(Option<KernelDirective>, String)> {
    let trimmed = code.trim_start_matches(['\n', '\r']);
    let (first, rest) = trimmed.split_once('\n').unwrap_or((trimmed, ""));
    let first = first.trim();
    if !first.starts_with("%%kernel") {
        return Ok((None, code.to_string()));
    }
    let args = shell_words(first.trim_start_matches("%%kernel"));
    let rest = rest.to_string();
    let Some(kind) = args.first() else {
        return Ok((Some(KernelDirective::List), rest));
    };
    let spec = match kind.as_str() {
        "list" => return Ok((Some(KernelDirective::List), rest)),
        "pixi" => {
            let mut env = "default".to_string();
            let mut it = args[1..].iter();
            while let Some(a) = it.next() {
                if a == "-e" || a == "--environment" {
                    env = it
                        .next()
                        .cloned()
                        .ok_or_else(|| anyhow!("-e needs a name"))?;
                } else if let Some(v) = a.strip_prefix("--environment=") {
                    env = v.to_string();
                }
            }
            let root = find_pixi_env(cwd, &env).ok_or_else(|| {
                anyhow!(
                    "No materialized pixi environment '{env}' found above {} (run `pixi install`).",
                    cwd.display()
                )
            })?;
            KernelSpec::Pixi { root, env }
        }
        "uv" => {
            let mut extra = Vec::new();
            let mut no_defaults = false;
            let mut it = args[1..].iter();
            while let Some(a) = it.next() {
                if a == "--with" {
                    extra.push(
                        it.next()
                            .cloned()
                            .ok_or_else(|| anyhow!("--with needs a package"))?,
                    );
                } else if let Some(v) = a.strip_prefix("--with=") {
                    extra.push(v.to_string());
                } else if a == "--no-default-packages" {
                    no_defaults = true;
                } else {
                    extra.push(a.clone());
                }
            }
            KernelSpec::Uv { extra, no_defaults }
        }
        "python" => {
            let p = args
                .get(1)
                .ok_or_else(|| anyhow!("%%kernel python needs a path"))?;
            KernelSpec::Python(PathBuf::from(p))
        }
        other => bail!("Unknown %%kernel target '{other}'. Use list, pixi, uv, or python."),
    };
    Ok((Some(KernelDirective::Switch(spec)), rest))
}

fn shell_words(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut has = false;
    for c in s.chars() {
        match (quote, c) {
            (Some(q), c) if c == q => quote = None,
            (Some(_), c) => cur.push(c),
            (None, '"' | '\'') => {
                quote = Some(c);
                has = true;
            }
            (None, c) if c.is_whitespace() => {
                if has || !cur.is_empty() {
                    out.push(std::mem::take(&mut cur));
                    has = false;
                }
            }
            (None, c) => cur.push(c),
        }
    }
    if has || !cur.is_empty() {
        out.push(cur);
    }
    out
}

pub(crate) fn default_spec(cwd: &Path) -> KernelSpec {
    if let Ok(p) = std::env::var("JCODE_IPYTHON_PYTHON")
        && !p.trim().is_empty()
    {
        return KernelSpec::Python(PathBuf::from(p));
    }
    if let Some(root) = find_pixi_env(cwd, "default") {
        let py = root.join(".pixi/envs/default/bin/python");
        let ok = std::process::Command::new(&py)
            .args(["-c", "import IPython"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if ok {
            return KernelSpec::Pixi {
                root,
                env: "default".into(),
            };
        }
    }
    KernelSpec::Uv {
        extra: Vec::new(),
        no_defaults: false,
    }
}

fn import_to_package(module: &str) -> String {
    let top = module.split('.').next().unwrap_or(module);
    match top {
        "PIL" => "pillow",
        "cv2" => "opencv-python",
        "yaml" => "pyyaml",
        "sklearn" => "scikit-learn",
        "bs4" => "beautifulsoup4",
        "skimage" => "scikit-image",
        "dateutil" => "python-dateutil",
        "dotenv" => "python-dotenv",
        "serial" => "pyserial",
        "Crypto" => "pycryptodome",
        "attr" => "attrs",
        "docx" => "python-docx",
        "pptx" => "python-pptx",
        "fitz" => "pymupdf",
        "magic" => "python-magic",
        other => other,
    }
    .to_string()
}

pub(crate) fn missing_module_hint(evalue: &str, spec: &KernelSpec) -> Option<String> {
    let start = evalue.find("No module named '")? + "No module named '".len();
    let module = &evalue[start..start + evalue[start..].find('\'')?];
    let pkg = import_to_package(module);
    let mut s = format!(
        "\nHint: '{module}' is not installed in this kernel. Do not `pip install` into it.\n"
    );
    match spec {
        KernelSpec::Uv { .. } => s.push_str(&format!(
            "  - For this session: run `%%kernel uv --with {pkg}` as the first line of a cell (restarts the kernel).\n"
        )),
        KernelSpec::Pixi { env, .. } => s.push_str(&format!(
            "  - This kernel runs in the project's pixi environment ({env}); add it with `pixi add {pkg}`.\n  - Or switch: `%%kernel uv --with {pkg}` (state is lost).\n"
        )),
        KernelSpec::Python(p) => s.push_str(&format!(
            "  - This kernel runs {}; install '{pkg}' there, or switch: `%%kernel uv --with {pkg}` (state is lost).\n",
            p.display()
        )),
    }
    s.push_str("  - If it is your project's own code, check the working directory and sys.path.");
    Some(s)
}

fn driver_dir() -> Result<PathBuf> {
    let base = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| dirs::home_dir().map(|h| h.join(".cache")))
        .ok_or_else(|| anyhow!("no cache directory"))?;
    let dir = base.join("jcode").join("ipython");
    std::fs::create_dir_all(&dir)?;
    for (name, body) in [
        ("ipython_driver.py", DRIVER_PY),
        ("jcode_ipython_helpers.py", HELPERS_PY),
    ] {
        let path = dir.join(name);
        if std::fs::read_to_string(&path).ok().as_deref() != Some(body) {
            let tmp = dir.join(format!("{name}.{}.tmp", std::process::id()));
            std::fs::write(&tmp, body)?;
            std::fs::rename(&tmp, &path)?;
        }
    }
    Ok(dir)
}

/// Env var that points at a `uv` binary to use before any search.
const UV_OVERRIDE_ENV: &str = "JCODE_UV";
/// Upper bound on the login-shell `command -v uv` lookup, so a slow profile cannot stall kernel start.
const UV_LOGIN_LOOKUP_TIMEOUT: Duration = Duration::from_secs(5);

/// The `uv` binary to run, and the directory to put first on the kernel's PATH when the daemon's
/// PATH does not already list it.
#[derive(Debug, Clone, PartialEq, Eq)]
struct UvLocation {
    program: PathBuf,
    path_dir: Option<PathBuf>,
}

/// Finds `uv`: the `JCODE_UV` override, then the PATH, then the login shell's PATH, then the
/// install dirs (`~/.local/bin`, `~/.cargo/bin`, `/usr/local/bin`). The error lists every place searched.
fn find_uv(
    override_bin: Option<&OsStr>,
    path_env: Option<&OsStr>,
    login_lookup: impl FnOnce() -> Option<PathBuf>,
    fallback_dirs: &[PathBuf],
) -> std::result::Result<UvLocation, String> {
    let mut searched = Vec::new();
    match override_bin.filter(|bin| !bin.is_empty()) {
        Some(bin) => {
            let path = PathBuf::from(bin);
            if is_executable_file(&path) {
                return Ok(uv_location(path, path_env));
            }
            searched.push(format!("{UV_OVERRIDE_ENV}={}", path.display()));
        }
        None => searched.push(format!("{UV_OVERRIDE_ENV} (unset)")),
    }
    let path_dirs: Vec<PathBuf> = path_env
        .map(|path| std::env::split_paths(path).collect())
        .unwrap_or_default();
    searched.push("PATH".to_string());
    for dir in path_dirs.iter().filter(|dir| !dir.as_os_str().is_empty()) {
        let candidate = dir.join("uv");
        if is_executable_file(&candidate) {
            return Ok(uv_location(candidate, path_env));
        }
    }
    searched.push("login shell ($SHELL -lc 'command -v uv')".to_string());
    if let Some(candidate) = login_lookup().filter(|path| is_executable_file(path)) {
        return Ok(uv_location(candidate, path_env));
    }
    for dir in fallback_dirs {
        let candidate = dir.join("uv");
        searched.push(candidate.display().to_string());
        if is_executable_file(&candidate) {
            return Ok(uv_location(candidate, path_env));
        }
    }
    Err(format!(
        "uv not found (searched: {}); install uv or set {UV_OVERRIDE_ENV} to its path",
        searched.join(", ")
    ))
}

/// A binary found outside the PATH gets its directory prepended to the kernel's PATH.
fn uv_location(program: PathBuf, path_env: Option<&OsStr>) -> UvLocation {
    let dir = program
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .map(Path::to_path_buf);
    let on_path = match (&dir, path_env) {
        (Some(dir), Some(path)) => std::env::split_paths(path).any(|entry| entry == *dir),
        _ => false,
    };
    UvLocation {
        program,
        path_dir: dir.filter(|_| !on_path),
    }
}

/// Install dirs searched after the PATH and the login shell.
fn uv_fallback_dirs(home: Option<&Path>) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(home) = home {
        dirs.push(home.join(".local/bin"));
        dirs.push(home.join(".cargo/bin"));
    }
    dirs.push(PathBuf::from("/usr/local/bin"));
    dirs
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    meta.is_file() && has_exec_bit(&meta)
}

#[cfg(unix)]
fn has_exec_bit(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o111 != 0
}

#[cfg(not(unix))]
fn has_exec_bit(_meta: &std::fs::Metadata) -> bool {
    true
}

/// The path `command -v uv` printed. Login profiles may print banners first, and an alias or
/// function name is not a path, so the last absolute-path line wins.
fn parse_command_v(stdout: &str) -> Option<PathBuf> {
    stdout
        .lines()
        .map(str::trim)
        .rev()
        .find(|line| line.starts_with('/'))
        .map(PathBuf::from)
}

/// Where the user's login shell finds `uv`, looked up once per process.
fn login_shell_uv() -> Option<PathBuf> {
    static LOOKUP: LazyLock<Option<PathBuf>> = LazyLock::new(query_login_shell_uv);
    LOOKUP.clone()
}

fn query_login_shell_uv() -> Option<PathBuf> {
    let shell = std::env::var_os("SHELL")
        .filter(|shell| !shell.is_empty())
        .unwrap_or_else(|| OsString::from("/bin/sh"));
    let mut child = std::process::Command::new(shell)
        .args(["-lc", "command -v uv"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let deadline = Instant::now() + UV_LOGIN_LOOKUP_TIMEOUT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    if !status.success() {
        return None;
    }
    let mut stdout_pipe = child.stdout.take()?;
    let mut stdout = String::new();
    std::io::Read::read_to_string(&mut stdout_pipe, &mut stdout).ok()?;
    parse_command_v(&stdout)
}

/// `uv` for this process: `JCODE_UV`, PATH, login shell, then the install dirs under `$HOME`.
fn locate_uv() -> Result<UvLocation> {
    let home = std::env::var_os("HOME")
        .filter(|home| !home.is_empty())
        .map(PathBuf::from);
    find_uv(
        std::env::var_os(UV_OVERRIDE_ENV).as_deref(),
        std::env::var_os("PATH").as_deref(),
        login_shell_uv,
        &uv_fallback_dirs(home.as_deref()),
    )
    .map_err(|message| anyhow!(message))
}

/// The kernel's PATH: `dir` first, then the daemon's own PATH entries.
fn path_with_dir_first(dir: &Path, path_env: Option<&OsStr>) -> OsString {
    let mut dirs = vec![dir.to_path_buf()];
    if let Some(path) = path_env {
        dirs.extend(std::env::split_paths(path));
    }
    std::env::join_paths(dirs).unwrap_or_else(|_| dir.as_os_str().to_owned())
}

/// Kills the kernel's process group when a cell's future is dropped mid-run (Stop aborts the
/// tool). The kernel leads its own group (`process_group(0)`), so whatever the cell spawned dies
/// with it. Disarmed when the cell finishes, so a normal cell keeps the kernel and its state.
struct CellKillGuard {
    pid: Option<u32>,
}

impl CellKillGuard {
    fn disarm(&mut self) {
        self.pid = None;
    }
}

impl Drop for CellKillGuard {
    fn drop(&mut self) {
        if let Some(pid) = self.pid {
            kill_kernel_group(pid);
        }
    }
}

#[cfg(unix)]
fn kill_kernel_group(pid: u32) {
    // SAFETY: kill(2) on the process group of our own kernel child.
    unsafe {
        libc::kill(-(pid as i32), libc::SIGKILL);
    }
}

#[cfg(not(unix))]
fn kill_kernel_group(_pid: u32) {}

fn spawn_command(spec: &KernelSpec, driver: &Path) -> Result<Command> {
    let mut cmd = match spec {
        KernelSpec::Python(p) => Command::new(p),
        KernelSpec::Pixi { root, env } => {
            let mut c = Command::new("pixi");
            c.arg("run")
                .arg("--manifest-path")
                .arg(root)
                .arg("-e")
                .arg(env)
                .arg("python");
            c
        }
        KernelSpec::Uv { extra, no_defaults } => {
            let uv = locate_uv()?;
            let mut c = Command::new(&uv.program);
            if let Some(dir) = &uv.path_dir {
                let path = path_with_dir_first(dir, std::env::var_os("PATH").as_deref());
                c.env("PATH", path);
            }
            c.args(["run", "--no-project", "--python", "3.11"]);
            for p in uv_packages(extra, *no_defaults) {
                c.arg("--with").arg(p);
            }
            c.arg("python");
            c
        }
    };
    cmd.arg("-u").arg(driver);
    Ok(cmd)
}

struct Kernel {
    child: StdMutex<Child>,
    pid: Option<u32>,
    stdin: Arc<Mutex<ChildStdin>>,
    stderr: Arc<StdMutex<String>>,
    spec: KernelSpec,
    python: String,
    version: String,
    /// Next `exec` id. Unique across concurrently running cells.
    exec_seq: AtomicU64,
    /// Waiting cells, keyed by exec id. The background reader dispatches each result to its waiter.
    pending: Arc<StdMutex<HashMap<u64, oneshot::Sender<Value>>>>,
    /// Tool context of each running cell, so callbacks from that cell use its call scope.
    active_cells: Arc<StdMutex<HashMap<u64, ToolContext>>>,
}

impl Kernel {
    async fn start(
        spec: KernelSpec,
        cwd: Option<&Path>,
        registry: WeakRegistry,
    ) -> Result<Arc<Self>> {
        let dir = driver_dir()?;
        let mut cmd = spawn_command(&spec, &dir.join("ipython_driver.py"))?;
        if let Some(cwd) = cwd {
            cmd.current_dir(cwd);
        }
        cmd.env("PYTHONUNBUFFERED", "1")
            .env("MPLBACKEND", "Agg")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        #[cfg(unix)]
        cmd.process_group(0);
        cleanup_stale_spills();
        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to start kernel ({})", spec.describe()))?;
        let pid = child.id();
        let stdin = child.stdin.take().context("kernel stdin")?;
        let lines = BufReader::new(child.stdout.take().context("kernel stdout")?).lines();
        let stderr = Arc::new(StdMutex::new(String::new()));
        let mut err_pipe = child.stderr.take().context("kernel stderr")?;
        let sink = stderr.clone();
        tokio::spawn(async move {
            let mut buf = [0u8; 8192];
            while let Ok(n) = err_pipe.read(&mut buf).await {
                if n == 0 {
                    break;
                }
                let mut s = sink.lock().unwrap();
                s.push_str(&String::from_utf8_lossy(&buf[..n]));
                if s.len() > 200_000 {
                    let cut = s.len() - 100_000;
                    let cut = (cut..s.len()).find(|i| s.is_char_boundary(*i)).unwrap_or(0);
                    s.drain(..cut);
                }
            }
        });
        let mut lines = lines;
        let ready = tokio::time::timeout(STARTUP_TIMEOUT, async {
            while let Some(line) = lines.next_line().await? {
                if let Ok(v) = serde_json::from_str::<Value>(&line)
                    && v["type"] == "ready"
                {
                    return Ok::<_, anyhow::Error>(Some(v));
                }
            }
            Ok(None)
        })
        .await;
        let ready = match ready {
            Ok(Ok(Some(v))) => v,
            other => {
                let _ = child.start_kill();
                let log = stderr.lock().unwrap().clone();
                let why = match other {
                    Err(_) => "timed out".to_string(),
                    Ok(Err(e)) => e.to_string(),
                    _ => "exited".to_string(),
                };
                bail!(
                    "IPython kernel failed to start ({}): {why}\n{}",
                    spec.describe(),
                    tail(&log, 4000)
                );
            }
        };
        stderr.lock().unwrap().clear();
        let stdin = Arc::new(Mutex::new(stdin));
        let pending: Arc<StdMutex<HashMap<u64, oneshot::Sender<Value>>>> =
            Arc::new(StdMutex::new(HashMap::new()));
        let active_cells: Arc<StdMutex<HashMap<u64, ToolContext>>> =
            Arc::new(StdMutex::new(HashMap::new()));
        let pending_reader = pending.clone();
        let active_reader = active_cells.clone();
        let stdin_reader = stdin.clone();
        tokio::spawn(async move {
            while let Ok(Some(line)) = lines.next_line().await {
                let Ok(v) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                match v["type"].as_str() {
                    Some("result") => {
                        let Some(id) = v["id"].as_u64() else {
                            continue;
                        };
                        let waiter = pending_reader.lock().unwrap().remove(&id);
                        if let Some(waiter) = waiter {
                            let _ = waiter.send(v);
                        }
                    }
                    Some("stream") => {
                        let Some(text) = v["text"].as_str() else {
                            continue;
                        };
                        let Some(id) = v["id"].as_u64() else {
                            continue;
                        };
                        let sink = active_reader
                            .lock()
                            .unwrap()
                            .get(&id)
                            .and_then(|ctx| ctx.execution_control.output_sink.clone());
                        if let Some(sink) = sink {
                            sink.append(text);
                        }
                    }
                    Some("call") => {
                        let ctx = v["exec_id"]
                            .as_u64()
                            .and_then(|id| active_reader.lock().unwrap().get(&id).cloned());
                        let registry = registry.clone();
                        let stdin = stdin_reader.clone();
                        tokio::spawn(async move {
                            let reply = match ctx {
                                Some(ctx) => serve_call(&registry, &v, &ctx).await,
                                None => json!({
                                    "type": "reply",
                                    "id": v["id"].clone(),
                                    "ok": false,
                                    "error": "ipython cell is no longer active"
                                }),
                            };
                            let _ = send_json(&stdin, &reply).await;
                        });
                    }
                    _ => {}
                }
            }
            // The kernel's stdout closed: wake every waiting cell with an error.
            pending_reader.lock().unwrap().clear();
        });
        Ok(Arc::new(Self {
            child: StdMutex::new(child),
            pid,
            stdin,
            stderr,
            python: ready["python"].as_str().unwrap_or("").to_string(),
            version: ready["version"].as_str().unwrap_or("").to_string(),
            spec,
            exec_seq: AtomicU64::new(0),
            pending,
            active_cells,
        }))
    }

    fn is_alive(&self) -> bool {
        let running = matches!(self.child.lock().unwrap().try_wait(), Ok(None));
        if !running {
            return false;
        }
        // A killed child can briefly stay unreaped from `try_wait`'s perspective while its
        // `/proc` entry is already a zombie. Treat that as dead so the next cell restarts.
        #[cfg(target_os = "linux")]
        if let Some(pid) = self.pid {
            let state = std::fs::read_to_string(format!("/proc/{pid}/stat"))
                .ok()
                .and_then(|s| s.get(s.rfind(')')? + 2..)?.chars().next());
            if !state.is_some_and(|c| c != 'Z' && c != 'X') {
                return false;
            }
        }
        true
    }

    fn kill(&self) {
        #[cfg(unix)]
        if let Some(pid) = self.pid {
            kill_kernel_group(pid);
        }
        if let Ok(mut child) = self.child.lock() {
            let _ = child.start_kill();
        }
    }

    async fn send(&self, v: Value) -> Result<()> {
        send_json(&self.stdin, &v).await
    }

    async fn interrupt(&self, exec_id: u64) -> Result<()> {
        self.send(json!({"type": "interrupt", "id": exec_id})).await
    }
}

async fn send_json(stdin: &Arc<Mutex<ChildStdin>>, v: &Value) -> Result<()> {
    let mut s = serde_json::to_string(v)?;
    s.push('\n');
    let mut stdin = stdin.lock().await;
    stdin.write_all(s.as_bytes()).await?;
    stdin.flush().await?;
    Ok(())
}

/// Removes a cell's pending waiter and context when execution ends or its future is dropped.
struct ExecCleanup {
    pending: Arc<StdMutex<HashMap<u64, oneshot::Sender<Value>>>>,
    active: Arc<StdMutex<HashMap<u64, ToolContext>>>,
    exec_id: u64,
}

impl Drop for ExecCleanup {
    fn drop(&mut self) {
        self.pending.lock().unwrap().remove(&self.exec_id);
        self.active.lock().unwrap().remove(&self.exec_id);
    }
}

fn tail(s: &str, max: usize) -> &str {
    if s.len() <= max {
        return s;
    }
    let mut i = s.len() - max;
    while !s.is_char_boundary(i) {
        i += 1;
    }
    &s[i..]
}

/// Keep a readable head and tail of oversized cell output and save the full text
/// to a private temp file so callers can inspect the middle with `read_lines`.
fn truncate_output_with_spill(text: &str, session_id: &str, exec_id: u64) -> String {
    const HEAD_CHARS: usize = 12_000;
    const TAIL_CHARS: usize = 16_000;
    let chars: Vec<char> = text.chars().collect();
    let total = chars.len();
    let omitted = total.saturating_sub(HEAD_CHARS + TAIL_CHARS);
    let safe: String = session_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .take(64)
        .collect();
    let name = format!("jcode-ipython-out-{safe}-{exec_id}.txt");
    let path = std::env::temp_dir().join(&name);
    let write_result = {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        options
            .open(&path)
            .and_then(|mut file| std::io::Write::write_all(&mut file, text.as_bytes()))
    };
    let spill_note = match write_result {
        Ok(()) => {
            format!(
                "\n... [truncated {} chars; full output saved to {} - inspect with read_lines()] ...\n",
                omitted,
                path.display()
            )
        }
        Err(_) => format!("\n... [truncated {omitted} chars] ...\n"),
    };
    let head: String = chars.iter().take(HEAD_CHARS).collect();
    let tail: String = chars.iter().skip(total - TAIL_CHARS).collect();
    format!("{head}{spill_note}{tail}")
}

/// Remove spill files from previous sessions once they are a day old.
fn cleanup_stale_spills() {
    let Ok(entries) = std::fs::read_dir(std::env::temp_dir()) else {
        return;
    };
    let cutoff = std::time::SystemTime::now()
        .checked_sub(std::time::Duration::from_secs(24 * 60 * 60))
        .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if !name.starts_with("jcode-ipython-out-") || !name.ends_with(".txt") {
            continue;
        }
        let is_old = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .map(|modified| modified < cutoff)
            .unwrap_or(false);
        if is_old {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

type KernelSlot = Arc<Mutex<Option<Arc<Kernel>>>>;
static KERNELS: LazyLock<StdMutex<HashMap<String, KernelSlot>>> =
    LazyLock::new(|| StdMutex::new(HashMap::new()));
/// Per-session environment chosen with `%%kernel`, reused on restarts.
static SESSION_SPECS: LazyLock<StdMutex<HashMap<String, KernelSpec>>> =
    LazyLock::new(|| StdMutex::new(HashMap::new()));

fn slot(session: &str) -> KernelSlot {
    KERNELS
        .lock()
        .unwrap()
        .entry(session.to_string())
        .or_default()
        .clone()
}

#[derive(Deserialize)]
struct IpythonInput {
    code: String,
    #[serde(default)]
    timeout_seconds: Option<f64>,
}

pub struct IpythonTool {
    registry: WeakRegistry,
}

impl IpythonTool {
    pub(super) fn new(registry: WeakRegistry) -> Self {
        Self { registry }
    }
}

async fn serve_call(registry: &WeakRegistry, v: &Value, ctx: &ToolContext) -> Value {
    let id = v["id"].clone();
    let tool = v["tool"].as_str().unwrap_or("").to_string();
    let args = v["args"].clone();
    let result: Result<(String, Vec<jcode_tool_types::ToolImage>)> = async {
        if tool == "__jcode_store__" {
            let text = session_store_call(&ctx.session_id, &args)?;
            return Ok((text, Vec::new()));
        }
        if tool == "__jcode_checkpoint__" {
            let text = session_checkpoint_call(&ctx.session_id, &args)?;
            return Ok((text, Vec::new()));
        }
        if tool == "__jcode_tools__" {
            let registry = registry
                .upgrade()
                .ok_or_else(|| anyhow!("tool registry unavailable"))?;
            let defs = registry.definitions(None).await;
            let action = args.get("action").and_then(Value::as_str).unwrap_or("list");
            let text = if action == "describe" {
                let wanted = args.get("name").and_then(Value::as_str).unwrap_or("");
                match defs.iter().find(|def| def.name == wanted) {
                    Some(def) => serde_json::to_string_pretty(&json!({
                        "name": def.name,
                        "description": def.description,
                        "parameters": def.input_schema,
                    }))?,
                    None => {
                        let names: Vec<_> = defs.iter().map(|d| d.name.as_str()).collect();
                        bail!("Unknown tool '{wanted}'. Available: {}", names.join(", "))
                    }
                }
            } else {
                let filter = args
                    .get("filter")
                    .and_then(Value::as_str)
                    .map(|s| s.to_lowercase());
                let mut list = Vec::new();
                for def in &defs {
                    let hay = format!("{} {}", def.name, def.description).to_lowercase();
                    if filter.as_ref().is_none_or(|f| hay.contains(f)) {
                        list.push(json!({
                            "name": def.name,
                            "description": def.description.lines().next().unwrap_or(""),
                        }));
                    }
                }
                serde_json::to_string_pretty(&list)?
            };
            return Ok((text, Vec::new()));
        }
        if FORBIDDEN_CALLBACK_TOOLS.contains(&tool.as_str()) {
            bail!("tool '{tool}' cannot be called from the ipython kernel");
        }
        let registry = registry
            .upgrade()
            .ok_or_else(|| anyhow!("tool registry unavailable"))?;
        let sub = ctx.for_subcall(format!("ipython-{tool}-{id}"));
        let out = registry.execute(&tool, args, sub).await?;
        Ok((out.output, out.images))
    }
    .await;
    match result {
        Ok((output, images)) => {
            let images: Vec<Value> = images
                .into_iter()
                .map(|image| {
                    json!({
                        "mime": image.media_type,
                        "data": image.data,
                        "label": image.label,
                    })
                })
                .collect();
            json!({"type": "reply", "id": id, "ok": true, "output": output, "images": images})
        }
        Err(e) => json!({"type": "reply", "id": id, "ok": false, "error": format!("{e:#}")}),
    }
}

static STORE_WRITE_LOCK: LazyLock<std::sync::Mutex<()>> =
    LazyLock::new(|| std::sync::Mutex::new(()));

fn session_store_path(session_id: &str) -> Result<PathBuf> {
    let safe: String = session_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect();
    if safe.is_empty() {
        bail!("session id is empty");
    }
    Ok(crate::storage::jcode_dir()?
        .join("codemode")
        .join(format!("{safe}.json")))
}

fn load_session_store(path: &Path) -> serde_json::Map<String, Value> {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|text| serde_json::from_str(&text).ok())
        .unwrap_or_default()
}

fn save_session_store(path: &Path, map: &serde_json::Map<String, Value>) -> Result<()> {
    if map.is_empty() {
        let _ = std::fs::remove_file(path);
        return Ok(());
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
        }
    }
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, Value::Object(map.clone()).to_string())?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

fn ipython_state_dir(session_id: &str) -> Option<std::path::PathBuf> {
    let safe: String = session_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect();
    crate::storage::jcode_dir()
        .ok()
        .map(|d| d.join("ipython-checkpoints").join(safe))
}

fn session_checkpoint_path(session_id: &str) -> Option<std::path::PathBuf> {
    ipython_state_dir(session_id).map(|dir| dir.join("checkpoint.bin"))
}

fn session_checkpoint_call(session_id: &str, args: &Value) -> Result<String> {
    const MAX_CHECKPOINT_BYTES: usize = 4 * 1024 * 1024;
    use base64::Engine as _;
    let action = args.get("action").and_then(Value::as_str).unwrap_or("load");
    let path = session_checkpoint_path(session_id);
    match action {
        "load" => {
            let Some(path) = path else {
                return Ok(json!({"data": null}).to_string());
            };
            match std::fs::read(&path) {
                Ok(bytes) if bytes.len() <= MAX_CHECKPOINT_BYTES => {
                    let data = base64::engine::general_purpose::STANDARD.encode(bytes);
                    Ok(json!({"data": data}).to_string())
                }
                _ => Ok(json!({"data": null}).to_string()),
            }
        }
        "save" => {
            let Some(path) = path else {
                return Ok("{}".into());
            };
            let encoded = args.get("data").and_then(Value::as_str).unwrap_or("");
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(encoded)
                .context("checkpoint payload is not valid base64")?;
            if bytes.len() > MAX_CHECKPOINT_BYTES {
                bail!(
                    "checkpoint is {} bytes; max is {MAX_CHECKPOINT_BYTES}",
                    bytes.len()
                );
            }
            let _guard = STORE_WRITE_LOCK.lock().unwrap();
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir)?;
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
                }
            }
            let tmp = path.with_extension("tmp");
            std::fs::write(&tmp, &bytes)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
            }
            std::fs::rename(&tmp, &path)?;
            Ok("{}".into())
        }
        "reset" => {
            if let Some(dir) = ipython_state_dir(session_id) {
                let _ = std::fs::remove_dir_all(dir);
            }
            Ok("{}".into())
        }
        other => bail!("unknown checkpoint action '{other}'"),
    }
}

fn session_store_call(session_id: &str, args: &Value) -> Result<String> {
    const MAX_VALUE_BYTES: usize = 4 * 1024 * 1024;
    const MAX_TOTAL_BYTES: usize = 32 * 1024 * 1024;
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .unwrap_or("items");
    if action == "reset_checkpoints" {
        if let Some(dir) = ipython_state_dir(session_id) {
            let _ = std::fs::remove_dir_all(dir);
        }
        return Ok("{}".into());
    }
    let path = session_store_path(session_id)?;
    let _guard = STORE_WRITE_LOCK.lock().unwrap();
    let mut map = load_session_store(&path);
    match action {
        "get" => {
            let key = args.get("key").and_then(Value::as_str).unwrap_or("");
            match map.get(key) {
                Some(value) => Ok(json!({"found": true, "value": value}).to_string()),
                None => Ok(json!({"found": false}).to_string()),
            }
        }
        "set" => {
            let key = args
                .get("key")
                .and_then(Value::as_str)
                .filter(|k| !k.is_empty())
                .context("store key must be a non-empty string")?;
            let value = args.get("value").cloned().unwrap_or(Value::Null);
            let encoded = value.to_string();
            if encoded.len() > MAX_VALUE_BYTES {
                bail!(
                    "store value for '{key}' is {} bytes; max is {MAX_VALUE_BYTES}",
                    encoded.len()
                );
            }
            map.insert(key.to_string(), value);
            let total: usize = map.values().map(|v| v.to_string().len()).sum();
            if total > MAX_TOTAL_BYTES {
                bail!("session store exceeds {MAX_TOTAL_BYTES} bytes");
            }
            save_session_store(&path, &map)?;
            Ok("{}".into())
        }
        "delete" => {
            let key = args.get("key").and_then(Value::as_str).unwrap_or("");
            let deleted = map.remove(key).is_some();
            if deleted {
                save_session_store(&path, &map)?;
            }
            Ok(json!({"deleted": deleted}).to_string())
        }
        "keys" => {
            let keys: Vec<_> = map.keys().cloned().collect();
            Ok(serde_json::to_string(&keys)?)
        }
        "items" => Ok(Value::Object(map.clone()).to_string()),
        "clear" => {
            save_session_store(&path, &serde_json::Map::new())?;
            Ok("{}".into())
        }
        other => bail!("unknown store action '{other}'"),
    }
}

fn list_environments(cwd: &Path, active: Option<&KernelSpec>) -> String {
    let mut s = String::from("Kernel environments:\n");
    if let Some(a) = active {
        s.push_str(&format!("  active: {}\n", a.describe()));
    } else {
        s.push_str("  active: (not started)\n");
    }
    if let Ok(p) = std::env::var("JCODE_IPYTHON_PYTHON") {
        s.push_str(&format!("  JCODE_IPYTHON_PYTHON={p}\n"));
    }
    match find_pixi_env(cwd, "default") {
        Some(root) => {
            let envs = std::fs::read_dir(root.join(".pixi/envs"))
                .map(|rd| {
                    rd.flatten()
                        .map(|e| e.file_name().to_string_lossy().into_owned())
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_default();
            s.push_str(&format!(
                "  pixi: {} (envs: {envs}); `%%kernel pixi [-e ENV]`\n",
                root.display()
            ));
        }
        None => s.push_str("  pixi: no materialized pixi environment in this project\n"),
    }
    s.push_str(&format!(
        "  uv: python 3.11 with {}; `%%kernel uv [--with PKG] [--no-default-packages]`; \
set {KERNEL_PACKAGES_ENV} to change the defaults\n",
        default_kernel_packages().join(", ")
    ));
    s.push_str("  python: `%%kernel python /abs/path/to/python` (needs IPython)\n");
    s
}

#[async_trait]
impl Tool for IpythonTool {
    fn name(&self) -> &str {
        "ipython"
    }

    fn concurrency_safety(&self) -> jcode_tool_core::ConcurrencySafety {
        jcode_tool_core::ConcurrencySafety::Parallel
    }

    fn description(&self) -> &str {
        DESCRIPTION
    }

    fn parameters_schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "code": {"type": "string", "description": "Python cell. Optional first-line %%kernel directive."},
                "timeout_seconds": {"type": "number", "description": "Cell time limit in seconds (default 20)."}
            },
            "required": ["code"]
        })
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let params: IpythonInput = serde_json::from_value(input)?;
        let cwd = ctx
            .working_dir
            .clone()
            .or_else(|| std::env::current_dir().ok())
            .unwrap_or_else(|| PathBuf::from("."));
        let timeout_secs = params
            .timeout_seconds
            .filter(|t| t.is_finite() && *t > 0.0)
            .unwrap_or(DEFAULT_TIMEOUT_SECS as f64)
            .min(MAX_TIMEOUT_SECS as f64);
        let (directive, code) = parse_directive(&params.code, &cwd)?;
        let slot = slot(&ctx.session_id);
        let mut preface = String::new();
        let mut selected_kernel: Option<Arc<Kernel>> = None;

        match directive {
            Some(KernelDirective::List) => {
                let guard = slot.lock().await;
                preface = list_environments(&cwd, guard.as_ref().map(|k| &k.spec));
            }
            Some(KernelDirective::Switch(spec)) => {
                // Verify the new env before replacing the old kernel.
                let kernel = Kernel::start(spec.clone(), Some(&cwd), self.registry.clone()).await?;
                preface = format!(
                    "Kernel switched to {} (Python {}, {}). Previous state discarded; saved variables are restored automatically.\n",
                    spec.describe(),
                    kernel.version,
                    kernel.python
                );
                SESSION_SPECS
                    .lock()
                    .unwrap()
                    .insert(ctx.session_id.clone(), spec);
                let old = {
                    let mut guard = slot.lock().await;
                    guard.replace(kernel.clone())
                };
                if let Some(old) = old
                    && !Arc::ptr_eq(&old, &kernel)
                {
                    old.kill();
                }
                selected_kernel = Some(kernel);
            }
            None => {}
        }
        if code.trim().is_empty() {
            return Ok(ToolOutput::new(preface.trim_end().to_string()).with_title("%%kernel"));
        }

        let kernel = match selected_kernel {
            Some(kernel) => kernel,
            None => {
                let mut guard = slot.lock().await;
                let alive = guard.as_ref().is_some_and(|k| k.is_alive());
                if !alive {
                    let restarted = guard.is_some();
                    let spec = SESSION_SPECS
                        .lock()
                        .unwrap()
                        .get(&ctx.session_id)
                        .cloned()
                        .unwrap_or_else(|| default_spec(&cwd));
                    let kernel = Kernel::start(spec, Some(&cwd), self.registry.clone()).await?;
                    if restarted {
                        preface.push_str("[kernel restarted; previous state lost]\n");
                    }
                    *guard = Some(kernel.clone());
                    kernel
                } else {
                    guard.as_ref().expect("kernel present").clone()
                }
            }
        };
        // The slot lock is released here: concurrent cells share this kernel and each waits on
        // its own result channel.
        kernel.stderr.lock().unwrap().clear();
        let exec_id = kernel.exec_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let (tx, rx) = oneshot::channel();
        kernel.pending.lock().unwrap().insert(exec_id, tx);
        kernel
            .active_cells
            .lock()
            .unwrap()
            .insert(exec_id, ctx.clone());
        let _cleanup = ExecCleanup {
            pending: kernel.pending.clone(),
            active: kernel.active_cells.clone(),
            exec_id,
        };
        // Dropping this future while the cell runs must not leave the cell running in the kernel.
        let mut cell_kill = CellKillGuard { pid: kernel.pid };
        // Stop kills the kernel group at once through the foreground registry. The drop guard
        // above only runs after the tool future is aborted, which waits out the cooperative window.
        let cell_group = kernel
            .pid
            .map(|pid| crate::foreground_process_registry::register(&ctx.session_id, pid));
        kernel
            .send(json!({"type": "exec", "id": exec_id, "code": code}))
            .await?;

        let started = Instant::now();
        let deadline = started + Duration::from_secs_f64(timeout_secs);
        let mut interrupted_at: Option<Instant> = None;
        let mut cancelled = false;
        let cancel = ctx.execution_control.cancel.clone();
        let cancel_fut = cancel.cancelled();
        tokio::pin!(cancel_fut);
        let mut rx = rx;
        let result: Option<Value> = loop {
            let wait_until = interrupted_at
                .map(|t| t + INTERRUPT_GRACE)
                .unwrap_or(deadline);
            let wait = tokio::time::timeout_at(wait_until.into(), &mut rx);
            tokio::select! {
                biased;
                res = wait => match res {
                Ok(Ok(v)) => break Some(v),
                Ok(Err(_)) => break None,
                Err(_) if interrupted_at.is_none() => {
                    if kernel.interrupt(exec_id).await.is_err() {
                        break None;
                    }
                    interrupted_at = Some(Instant::now());
                }
                Err(_) => break None,
                },
                _ = &mut cancel_fut, if !cancelled => {
                    cancelled = true;
                    if interrupted_at.is_none() {
                        let _ = kernel
                            .send(json!({"type": "interrupt", "id": exec_id, "force_children": true}))
                            .await;
                        interrupted_at = Some(Instant::now());
                    }
                }
            }
        };
        cell_kill.disarm();
        drop(cell_group);
        let elapsed = started.elapsed().as_secs_f64();
        let fd_output = std::mem::take(&mut *kernel.stderr.lock().unwrap());
        let spec = kernel.spec.clone();

        let Some(res) = result else {
            // Kernel died or ignored the interrupt: drop it so the next call restarts.
            {
                let mut guard = slot.lock().await;
                if guard.as_ref().is_some_and(|k| Arc::ptr_eq(k, &kernel)) {
                    guard.take();
                }
            }
            kernel.kill();
            let mut out = preface;
            out.push_str(&fd_output);
            out.push_str(&format!(
                "\nIPython kernel {} after {elapsed:.1}s; state was reset. Re-run with a larger timeout_seconds.",
                if interrupted_at.is_some() { "did not respond to interrupt" } else { "exited" }
            ));
            return Ok(ToolOutput::new(out).with_title(format!("ipython · {elapsed:.1}s")));
        };

        let mut out = preface;
        for key in ["stdout", "stderr"] {
            if let Some(s) = res[key].as_str() {
                out.push_str(s);
            }
        }
        out.push_str(&fd_output);
        if let Some(r) = res["result"].as_str() {
            if !out.is_empty() && !out.ends_with('\n') {
                out.push('\n');
            }
            out.push_str(&format!("Out: {r}\n"));
        }
        if let Some(err) = res["error"].as_object() {
            let ename = err.get("ename").and_then(Value::as_str).unwrap_or("");
            let evalue = err.get("evalue").and_then(Value::as_str).unwrap_or("");
            if ename == "KeyboardInterrupt" && interrupted_at.is_some() {
                out.push_str(&format!(
                    "\nIPython cell exceeded its {timeout_secs:.0}s time limit and was interrupted. Re-run with timeout_seconds=<n> for a longer cell."
                ));
            } else if ename == "ModuleNotFoundError"
                && let Some(hint) = missing_module_hint(evalue, &spec)
            {
                out.push_str(&hint);
            }
        }
        if out.chars().count() > MAX_OUTPUT_CHARS {
            out = truncate_output_with_spill(&out, &ctx.session_id, exec_id);
        }
        if out.trim().is_empty() {
            out = "(no output)".into();
        }
        let mut output = ToolOutput::new(out)
            .with_title(format!("ipython · {elapsed:.1}s"))
            .with_metadata(json!({"elapsed_seconds": elapsed, "kernel": spec.describe()}));
        if let Some(images) = res["images"].as_array() {
            for img in images {
                if let (Some(mime), Some(data)) = (img["mime"].as_str(), img["data"].as_str()) {
                    output = output.with_image(mime, data);
                }
            }
        }
        Ok(output)
    }
}

#[cfg(test)]
#[path = "ipython_tests.rs"]
mod tests;
