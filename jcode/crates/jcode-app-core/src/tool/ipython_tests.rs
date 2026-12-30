use super::*;
use crate::tool::Registry;
use jcode_tool_core::ToolExecutionMode;

#[test]
fn directive_parsing() {
    let cwd = std::env::temp_dir();
    assert_eq!(
        parse_directive("x = 1", &cwd).unwrap(),
        (None, "x = 1".into())
    );
    let (d, rest) = parse_directive("%%kernel\nprint(1)", &cwd).unwrap();
    assert_eq!(d, Some(KernelDirective::List));
    assert_eq!(rest, "print(1)");
    let (d, _) =
        parse_directive("%%kernel uv --with scikit-learn --with \"pandas<2\"", &cwd).unwrap();
    assert_eq!(
        d,
        Some(KernelDirective::Switch(KernelSpec::Uv {
            extra: vec!["scikit-learn".into(), "pandas<2".into()],
            no_defaults: false
        }))
    );
    let (d, _) = parse_directive("%%kernel python /usr/bin/python3", &cwd).unwrap();
    assert_eq!(
        d,
        Some(KernelDirective::Switch(KernelSpec::Python(
            "/usr/bin/python3".into()
        )))
    );
    assert!(parse_directive("%%kernel bogus", &cwd).is_err());
}

#[test]
fn pixi_env_discovery() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("pixi.toml"), "").unwrap();
    let bin = dir.path().join(".pixi/envs/dev/bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(bin.join("python"), "").unwrap();
    let sub = dir.path().join("src");
    std::fs::create_dir_all(&sub).unwrap();
    assert_eq!(find_pixi_env(&sub, "dev").as_deref(), Some(dir.path()));
    assert!(find_pixi_env(&sub, "default").is_none());
    let (d, _) = parse_directive("%%kernel pixi -e dev", &sub).unwrap();
    assert!(
        matches!(d, Some(KernelDirective::Switch(KernelSpec::Pixi { env, .. })) if env == "dev")
    );
}

#[test]
fn module_hint_maps_package() {
    let uv = KernelSpec::Uv {
        extra: vec![],
        no_defaults: false,
    };
    let hint = missing_module_hint("No module named 'PIL'", &uv).unwrap();
    assert!(hint.contains("%%kernel uv --with pillow"));
    assert!(missing_module_hint("other", &uv).is_none());
    let uvp = uv_packages(&["numpy".into(), "torch".into()], false);
    assert_eq!(uvp.iter().filter(|p| *p == "numpy").count(), 1);
    assert!(uvp.contains(&"torch".to_string()));
}

fn make_executable(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
}

fn make_executable_file(path: &Path) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, "#!/bin/sh\n").unwrap();
    make_executable(path);
}

/// A PATH without uv (a daemon started with a bare environment) still finds uv in ~/.local/bin or
/// ~/.cargo/bin, and the error names every place it searched when uv is nowhere.
#[test]
fn uv_resolves_from_install_dirs_when_path_lacks_uv() {
    let bare_path = tempfile::tempdir().unwrap();
    let path_env = bare_path.path().as_os_str();
    let home = tempfile::tempdir().unwrap();
    let fallbacks = uv_fallback_dirs(Some(home.path()));
    assert_eq!(fallbacks[0], home.path().join(".local/bin"));
    assert_eq!(fallbacks[1], home.path().join(".cargo/bin"));

    let err = find_uv(
        Some(std::ffi::OsStr::new("/nonexistent/uv")),
        Some(path_env),
        || None,
        &fallbacks,
    )
    .unwrap_err();
    assert!(
        err.starts_with("uv not found (searched: JCODE_UV=/nonexistent/uv, PATH, login shell"),
        "{err}"
    );
    assert!(
        err.contains(&home.path().join(".cargo/bin/uv").display().to_string()),
        "{err}"
    );

    let local = home.path().join(".local/bin/uv");
    make_executable_file(&local);
    let found = find_uv(None, Some(path_env), || None, &fallbacks).unwrap();
    assert_eq!(
        found,
        UvLocation {
            program: local.clone(),
            path_dir: Some(home.path().join(".local/bin")),
        }
    );

    std::fs::remove_file(&local).unwrap();
    let cargo = home.path().join(".cargo/bin/uv");
    make_executable_file(&cargo);
    let found = find_uv(None, Some(path_env), || None, &fallbacks).unwrap();
    assert_eq!(found.program, cargo);
}

/// Order: JCODE_UV, then uv on PATH, then the login shell, then the install dirs.
#[test]
fn uv_lookup_order_is_override_path_login_then_install_dirs() {
    let root = tempfile::tempdir().unwrap();
    let override_bin = root.path().join("custom/uv");
    let on_path = root.path().join("on-path");
    let login = root.path().join("login");
    let local = root.path().join("local-bin");
    for bin in [
        override_bin.clone(),
        on_path.join("uv"),
        login.join("uv"),
        local.join("uv"),
    ] {
        make_executable_file(&bin);
    }
    let path_os = std::env::join_paths([&on_path]).unwrap();
    let path_env = path_os.as_os_str();
    let empty = std::ffi::OsString::new();
    let fallbacks = vec![local.clone()];
    let never_login = || -> Option<PathBuf> { panic!("login shell must not run") };

    let found = find_uv(
        Some(override_bin.as_os_str()),
        Some(path_env),
        never_login,
        &fallbacks,
    )
    .unwrap();
    assert_eq!(
        found,
        UvLocation {
            program: override_bin.clone(),
            path_dir: Some(root.path().join("custom")),
        }
    );

    let found = find_uv(None, Some(path_env), never_login, &fallbacks).unwrap();
    assert_eq!(
        found,
        UvLocation {
            program: on_path.join("uv"),
            path_dir: None,
        }
    );

    let found = find_uv(
        None,
        Some(empty.as_os_str()),
        || Some(login.join("uv")),
        &fallbacks,
    )
    .unwrap();
    assert_eq!(
        found,
        UvLocation {
            program: login.join("uv"),
            path_dir: Some(login.clone()),
        }
    );

    let found = find_uv(None, Some(empty.as_os_str()), || None, &fallbacks).unwrap();
    assert_eq!(found.program, local.join("uv"));
}

#[test]
fn login_shell_output_names_the_uv_path() {
    assert_eq!(
        parse_command_v("Welcome banner\n/home/u/.local/bin/uv\n"),
        Some(PathBuf::from("/home/u/.local/bin/uv"))
    );
    // An alias or function name is not a path.
    assert_eq!(parse_command_v("uv\n"), None);
    assert_eq!(parse_command_v(""), None);
}

#[cfg(unix)]
#[test]
fn kernel_path_puts_uv_dir_first() {
    let path = path_with_dir_first(
        Path::new("/opt/uv/bin"),
        Some(std::ffi::OsStr::new("/usr/bin:/bin")),
    );
    assert_eq!(path.to_str(), Some("/opt/uv/bin:/usr/bin:/bin"));
}

#[test]
fn kernel_package_overrides_match_pi() {
    let defaults = resolve_kernel_packages("");
    assert_eq!(
        defaults,
        [
            "pillow",
            "numpy",
            "polars",
            "matplotlib",
            "playwright",
            "requests",
            "scipy",
            "tabulate",
            "pyyaml"
        ]
    );
    let added = resolve_kernel_packages("scikit-learn,openpyxl,polars<1");
    assert!(added.contains(&"scikit-learn".to_string()));
    assert!(added.contains(&"polars<1".to_string()));
    assert!(
        !added.contains(&"polars".to_string()),
        "polars<1 replaces polars"
    );
    assert!(!resolve_kernel_packages("-scipy").contains(&"scipy".to_string()));
    assert_eq!(
        resolve_kernel_packages("=numpy,pillow"),
        ["numpy", "pillow"]
    );
    assert!(resolve_kernel_packages("none").is_empty());
    assert_eq!(uv_packages(&[], true), ["ipykernel"]);
}

/// Live kernel test; runs only when JCODE_IPYTHON_TEST_PYTHON points at a
/// Python with IPython installed.
#[tokio::test]
async fn live_kernel_persists_times_out_and_shows_images() {
    let Ok(py) = std::env::var("JCODE_IPYTHON_TEST_PYTHON") else {
        return;
    };
    let _serial = LIVE_KERNEL_TESTS.lock().await;
    let registry = Registry::empty();
    let tool = IpythonTool::new(registry.downgrade());
    let session = format!("ipython-test-{}", std::process::id());
    let ctx = || ToolContext {
        session_id: session.clone(),
        message_id: "m".into(),
        tool_call_id: "t".into(),
        working_dir: Some(std::env::temp_dir()),
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    };
    let run = |code: String, t: Option<f64>| {
        let tool = &tool;
        let c = ctx();
        async move {
            tool.execute(json!({"code": code, "timeout_seconds": t}), c)
                .await
                .unwrap()
        }
    };
    let out = run(format!("%%kernel python {py}\nx = 41"), None).await;
    assert!(out.output.contains("Kernel switched"), "{}", out.output);
    let out = run("print(x + 1)\nx".into(), None).await;
    assert!(out.output.contains("42"), "{}", out.output);
    assert!(out.output.contains("Out: 41"), "{}", out.output);
    let out = run("import time\ntime.sleep(30)".into(), Some(1.0)).await;
    assert!(out.output.contains("time limit"), "{}", out.output);
    let out = run("x".into(), None).await;
    assert!(
        out.output.contains("41"),
        "state survives interrupt: {}",
        out.output
    );
    let out = run("import nonexistent_pkg_zz".into(), None).await;
    assert!(out.output.contains("Hint:"), "{}", out.output);
    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    let out = run(
        format!("import base64\nshow_image(base64.b64decode('{png}'), max_size=None)"),
        None,
    )
    .await;
    assert_eq!(out.images.len(), 1, "{}", out.output);
    let out = run(
        "print(len(rg_files(path='.', max_files=3)) <= 3)".into(),
        None,
    )
    .await;
    assert!(
        out.output.contains("True") || out.output.contains("rg"),
        "{}",
        out.output
    );
    assert!(
        !out.output.contains("hint:"),
        "helpers must not trigger the shell hint: {}",
        out.output
    );
    let out = run(
        "print(read_lines(__import__('os').devnull))\nprint('bg' in dir())".into(),
        None,
    )
    .await;
    assert!(out.output.contains("no lines in range"), "{}", out.output);
    assert!(
        out.output.contains("False"),
        "the bg(...) helper is gone: {}",
        out.output
    );
    let out = run(
        "import subprocess\nsubprocess.run('head -1 /dev/null', shell=True)".into(),
        None,
    )
    .await;
    assert!(
        out.output.contains("hint:") && out.output.contains("read_lines"),
        "{}",
        out.output
    );
    let out = run("jcode_tool('nope')".into(), None).await;
    assert!(
        out.output.contains("RuntimeError") || out.output.contains("Unknown"),
        "{}",
        out.output
    );

    // swarm() routes through Registry::execute to the registered swarm tool
    // with the native schema, without any model call.
    let seen = Arc::new(StdMutex::new(None::<Value>));
    registry
        .register("swarm".into(), Arc::new(RecordingSwarm(seen.clone())))
        .await;
    let out = run(
        "print(swarm('spawn', label='auth-review', prompt='Review auth'))".into(),
        None,
    )
    .await;
    assert!(out.output.contains("spawned:auth-review"), "{}", out.output);
    let args = seen.lock().unwrap().clone().expect("swarm called");
    assert_eq!(args["action"], "spawn");
    assert_eq!(args["label"], "auth-review");
    assert_eq!(args["prompt"], "Review auth");
    let out = run("jcode_tool('ipython', code='1')".into(), None).await;
    assert!(out.output.contains("cannot be called"), "{}", out.output);
    let out = run("print('x' in state()['variables'])".into(), None).await;
    assert!(out.output.contains("True"), "state(): {}", out.output);
    let out = run(
        "print(tools.swarm(action='spawn', label='proxy'))".into(),
        None,
    )
    .await;
    assert!(
        out.output.contains("spawned:proxy"),
        "tools proxy: {}",
        out.output
    );
    let out = run(
        "r = sh('echo out; echo err >&2')\nprint(r.returncode, r.stdout.strip(), r.stderr.strip())"
            .into(),
        None,
    )
    .await;
    assert!(out.output.contains("0 out err"), "sh(): {}", out.output);
    let out = run("sh('sleep 5', timeout=0.2)".into(), None).await;
    assert!(
        out.output.contains("timed out"),
        "sh timeout: {}",
        out.output
    );
    let out = run("%%bash\necho magic-ok".into(), None).await;
    assert!(
        out.output.contains("magic-ok"),
        "%%bash magic: {}",
        out.output
    );
    let out = run("!echo bang-ok".into(), None).await;
    assert!(out.output.contains("bang-ok"), "! command: {}", out.output);
    let out = run(
        "store['probe'] = {'a': 1}\nprint(store['probe'])".into(),
        None,
    )
    .await;
    assert!(out.output.contains("{'a': 1}"), "store: {}", out.output);
    let out = run("print(list(store))".into(), None).await;
    assert!(out.output.contains("probe"), "store keys: {}", out.output);
    let _ = run(
        "store.clear()\nreset_state(include_store=True)".into(),
        None,
    )
    .await;
}

#[tokio::test]
async fn live_variables_restore_after_kernel_switch() {
    let Ok(py) = std::env::var("JCODE_IPYTHON_TEST_PYTHON") else {
        return;
    };
    let _serial = LIVE_KERNEL_TESTS.lock().await;
    let registry = Registry::empty();
    let tool = IpythonTool::new(registry.downgrade());
    let session = format!("ipython-checkpoint-{}", std::process::id());
    let ctx = || ToolContext {
        session_id: session.clone(),
        message_id: "m".into(),
        tool_call_id: "t".into(),
        working_dir: Some(std::env::temp_dir()),
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    };
    let out = tool
        .execute(
            json!({"code": format!("%%kernel python {py}\nrestored_value = {{'a': [1, 2]}}")}),
            ctx(),
        )
        .await
        .unwrap();
    assert!(out.output.contains("Kernel switched"), "{}", out.output);
    let out = tool
        .execute(
            json!({"code": format!("%%kernel python {py}\nprint(restored_value)")}),
            ctx(),
        )
        .await
        .unwrap();
    assert!(
        out.output.contains("{'a': [1, 2]}"),
        "variable checkpoint should restore after kernel restart: {}",
        out.output
    );
}

/// A subprocess started from a cell must not inherit the protocol pipe: `cat` (or `rg PATTERN` with no path)
/// would read the host's next exec line, so the following cells came back late or empty.
#[tokio::test]
async fn live_kernel_children_do_not_read_the_protocol_pipe() {
    let Ok(py) = std::env::var("JCODE_IPYTHON_TEST_PYTHON") else {
        return;
    };
    let _serial = LIVE_KERNEL_TESTS.lock().await;
    let registry = Registry::empty();
    let tool = IpythonTool::new(registry.downgrade());
    let session = format!("ipython-stdin-test-{}", std::process::id());
    let run = |code: &str, t: f64| {
        let tool = &tool;
        let c = ToolContext {
            session_id: session.clone(),
            message_id: "m".into(),
            tool_call_id: "t".into(),
            working_dir: Some(std::env::temp_dir()),
            stdin_request_tx: None,
            graceful_shutdown_signal: None,
            execution_mode: ToolExecutionMode::Direct,
            execution_control: Default::default(),
        };
        let code = code.to_string();
        async move {
            tool.execute(json!({"code": code, "timeout_seconds": t}), c)
                .await
                .unwrap()
        }
    };
    let out = run(&format!("%%kernel python {py}\nimport subprocess"), 30.0).await;
    assert!(out.output.contains("Kernel switched"), "{}", out.output);
    // A child that reads stdin sees EOF at once instead of the host's protocol lines.
    let out = run(
        "print(repr(subprocess.run(['cat'], capture_output=True, text=True).stdout))",
        10.0,
    )
    .await;
    assert!(out.output.contains("''"), "{}", out.output);
    let started = Instant::now();
    let out = run("print('after')", 10.0).await;
    assert!(out.output.contains("after"), "{}", out.output);
    assert!(started.elapsed() < Duration::from_secs(5), "{}", out.output);
    // The next cell's output is its own, not a previous cell's.
    let out = run("print('second')", 10.0).await;
    assert_eq!(out.output.trim(), "second");
}

struct DelayedEcho;

#[async_trait]
impl Tool for DelayedEcho {
    fn name(&self) -> &str {
        "delayed_echo"
    }
    fn description(&self) -> &str {
        "test delayed echo"
    }
    fn parameters_schema(&self) -> Value {
        json!({"type": "object"})
    }
    async fn execute(&self, input: Value, _ctx: ToolContext) -> Result<ToolOutput> {
        let value = input["value"].as_str().unwrap_or("").to_string();
        let delay = input["delay_ms"].as_u64().unwrap_or(0);
        tokio::time::sleep(Duration::from_millis(delay)).await;
        Ok(ToolOutput::new(format!("echo:{value}")))
    }
}

/// Concurrent cells in one session share a kernel but not a queue: both run at
/// once, and callbacks from each are routed back to the right cell.
#[tokio::test]
async fn live_concurrent_cells_run_in_parallel_and_route_callbacks() {
    let Ok(py) = std::env::var("JCODE_IPYTHON_TEST_PYTHON") else {
        return;
    };
    let _serial = LIVE_KERNEL_TESTS.lock().await;
    let registry = Registry::empty();
    registry
        .register("delayed_echo".into(), Arc::new(DelayedEcho))
        .await;
    let tool = IpythonTool::new(registry.downgrade());
    let session = format!("ipython-concurrent-test-{}", std::process::id());
    let ctx = || ToolContext {
        session_id: session.clone(),
        message_id: "m".into(),
        tool_call_id: "t".into(),
        working_dir: Some(std::env::temp_dir()),
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    };
    let out = tool
        .execute(
            json!({"code": format!("%%kernel python {py}\nx = 1"), "timeout_seconds": 30.0}),
            ctx(),
        )
        .await
        .unwrap();
    assert!(out.output.contains("Kernel switched"), "{}", out.output);

    let started = Instant::now();
    let a = tool.execute(
        json!({
            "code": "print(jcode_tool('delayed_echo', value='A', delay_ms=600))",
            "timeout_seconds": 30.0
        }),
        ctx(),
    );
    let b = tool.execute(
        json!({
            "code": "print(jcode_tool('delayed_echo', value='B', delay_ms=600))",
            "timeout_seconds": 30.0
        }),
        ctx(),
    );
    let (a, b) = tokio::join!(a, b);
    let elapsed = started.elapsed();
    let a = a.unwrap();
    let b = b.unwrap();
    assert!(a.output.contains("echo:A"), "{}", a.output);
    assert!(b.output.contains("echo:B"), "{}", b.output);
    assert!(
        elapsed < Duration::from_millis(1100),
        "concurrent cells serialized: {elapsed:?} ({} / {})",
        a.output,
        b.output
    );
    let out = tool
        .execute(json!({"code": "print(x)"}), ctx())
        .await
        .unwrap();
    assert!(out.output.contains('1'), "{}", out.output);
}

struct RecordingSwarm(Arc<StdMutex<Option<Value>>>);

#[async_trait]
impl Tool for RecordingSwarm {
    fn name(&self) -> &str {
        "swarm"
    }
    fn description(&self) -> &str {
        "test swarm"
    }
    fn parameters_schema(&self) -> Value {
        json!({"type": "object"})
    }
    async fn execute(&self, input: Value, _ctx: ToolContext) -> Result<ToolOutput> {
        let label = input["label"].as_str().unwrap_or("").to_string();
        *self.0.lock().unwrap() = Some(input);
        Ok(ToolOutput::new(format!("spawned:{label}")))
    }
}

#[cfg(target_os = "linux")]
fn process_alive(pid: u32) -> bool {
    // /proc/<pid>/stat is "pid (comm) state ..."; a zombie (Z) has already exited.
    std::fs::read_to_string(format!("/proc/{pid}/stat"))
        .ok()
        .and_then(|s| s.get(s.rfind(')')? + 2..)?.chars().next())
        .is_some_and(|state| state != 'Z' && state != 'X')
}

/// The live-kernel tests start and kill kernels in one process; run them one at a time.
#[cfg(target_os = "linux")]
static LIVE_KERNEL_TESTS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// Stop aborts the tool future while a cell runs. The cell's kernel and the
/// children it spawned must die with it, not keep running until the cell's timeout.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn dropping_running_cell_kills_kernel_and_its_children() {
    let Ok(py) = std::env::var("JCODE_IPYTHON_TEST_PYTHON") else {
        return;
    };
    let _serial = LIVE_KERNEL_TESTS.lock().await;
    let registry = Registry::empty();
    let tool = IpythonTool::new(registry.downgrade());
    let session = format!("ipython-stop-test-{}", std::process::id());
    let ctx = || ToolContext {
        session_id: session.clone(),
        message_id: "m".into(),
        tool_call_id: "t".into(),
        working_dir: Some(std::env::temp_dir()),
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    };
    let pidfile = std::env::temp_dir().join(format!("ipython-stop-{}.pids", std::process::id()));
    let _ = std::fs::remove_file(&pidfile);
    let out = tool
        .execute(
            json!({"code": format!("%%kernel python {py}\nx = 1"), "timeout_seconds": 60.0}),
            ctx(),
        )
        .await
        .unwrap();
    assert!(out.output.contains("Kernel switched"), "{}", out.output);

    let pidfile_str = pidfile.display().to_string();
    let code = [
        "import os, subprocess, time".to_string(),
        "child = subprocess.Popen(['sleep', '600'])".to_string(),
        format!("open('{pidfile_str}.tmp', 'w').write(f'{{os.getpid()}} {{child.pid}}')"),
        format!("os.replace('{pidfile_str}.tmp', '{pidfile_str}')"),
        "time.sleep(600)".to_string(),
    ]
    .join("\n");
    let cell = tool.execute(json!({"code": code, "timeout_seconds": 60.0}), ctx());
    let ready = async {
        loop {
            if std::fs::read_to_string(&pidfile).is_ok_and(|s| s.split_whitespace().count() == 2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    tokio::select! {
        _ = cell => panic!("cell finished before it was stopped"),
        r = tokio::time::timeout(Duration::from_secs(30), ready) => {
            r.expect("cell never started");
        }
    }
    // The cell future is dropped here, as Stop does by aborting the tool.
    let pids: Vec<u32> = std::fs::read_to_string(&pidfile)
        .unwrap()
        .split_whitespace()
        .map(|t| t.parse().unwrap())
        .collect();
    let (kernel_pid, child_pid) = (pids[0], pids[1]);
    let stopped = Instant::now();
    while process_alive(kernel_pid) || process_alive(child_pid) {
        assert!(
            stopped.elapsed() < Duration::from_secs(1),
            "cell kept running after Stop (kernel pid {kernel_pid} alive: {}, child pid {child_pid} alive: {})",
            process_alive(kernel_pid),
            process_alive(child_pid)
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    // The next cell runs in a fresh kernel and says so.
    let out = tool
        .execute(json!({"code": "print('after stop')"}), ctx())
        .await
        .unwrap();
    assert!(out.output.contains("after stop"), "{}", out.output);
    assert!(out.output.contains("kernel restarted"), "{}", out.output);
    let _ = std::fs::remove_file(&pidfile);
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn stop_kills_running_cell_at_once() {
    let Ok(py) = std::env::var("JCODE_IPYTHON_TEST_PYTHON") else {
        return;
    };
    let _serial = LIVE_KERNEL_TESTS.lock().await;
    let registry = Registry::empty();
    let tool = IpythonTool::new(registry.downgrade());
    let session = format!("ipython-stop-prompt-{}", std::process::id());
    let ctx = || ToolContext {
        session_id: session.clone(),
        message_id: "m".into(),
        tool_call_id: "t".into(),
        working_dir: Some(std::env::temp_dir()),
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    };
    let out = tool
        .execute(
            json!({"code": format!("%%kernel python {py}\nx = 1"), "timeout_seconds": 120.0}),
            ctx(),
        )
        .await
        .unwrap();
    assert!(out.output.contains("Kernel switched"), "{}", out.output);

    let started = Instant::now();
    let run = tool.execute(
        json!({"code": "import time\ntime.sleep(120)", "timeout_seconds": 120.0}),
        ctx(),
    );
    let stop = async {
        let deadline = Instant::now() + Duration::from_secs(10);
        while crate::foreground_process_registry::registered_count(&session) == 0 {
            assert!(
                Instant::now() < deadline,
                "cell never registered its kernel group"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let killed_at = Instant::now();
        let killed = crate::foreground_process_registry::kill_session(&session);
        (killed, killed_at)
    };
    let (res, (killed, killed_at)) = tokio::join!(run, stop);
    assert_eq!(killed, 1);
    res.unwrap();
    assert!(
        killed_at.elapsed() < Duration::from_secs(5),
        "cell returned {:?} after the Stop kill",
        killed_at.elapsed()
    );
    assert!(started.elapsed() < Duration::from_secs(60));
}
