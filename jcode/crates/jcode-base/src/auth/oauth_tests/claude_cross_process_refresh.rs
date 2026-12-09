//! Two jcode processes that share one Claude credentials file must not spend
//! the same refresh token twice. Anthropic rotates refresh tokens, so a second
//! POST of an already-rotated token is rejected and can revoke the account's
//! token family. Each child is this test binary re-run with `CHILD_ENV` set, so
//! every child has its own in-process refresh coordinator, as two real jcode
//! processes do. The token endpoint is a loopback listener that counts spends.
use super::*;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

const CHILD_ENV: &str = "JCODE_CLAUDE_REFRESH_RACE_DIR";
const LABEL: &str = "claude-otter";
const OLD_REFRESH: &str = "rt-old";
const NEW_REFRESH: &str = "rt-new";
const NEW_ACCESS: &str = "at-new";
const CHILDREN: usize = 2;

fn wait_for_file(path: &Path, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while !path.exists() {
        if Instant::now() > deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    true
}

/// Answer token POSTs one at a time. The first spend of the old refresh token
/// rotates it after a delay that keeps the other process inside its window;
/// any later spend of the old token is rejected like a reused refresh token.
fn serve_token_endpoint(
    listener: TcpListener,
    stop: Arc<AtomicBool>,
    old_spends: Arc<AtomicUsize>,
) {
    listener.set_nonblocking(true).unwrap();
    while !stop.load(Ordering::SeqCst) {
        match listener.accept() {
            Ok((stream, _)) => {
                stream.set_nonblocking(false).unwrap();
                answer_token_post(stream, &old_spends);
            }
            Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(_) => break,
        }
    }
}

fn answer_token_post(mut stream: TcpStream, old_spends: &AtomicUsize) {
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut content_length = 0usize;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap_or(0) == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            break;
        }
        if let Some((key, value)) = trimmed.split_once(':')
            && key.trim().eq_ignore_ascii_case("content-length")
        {
            content_length = value.trim().parse().unwrap_or(0);
        }
    }
    let mut body = vec![0u8; content_length];
    reader.read_exact(&mut body).unwrap();
    let presented = serde_json::from_slice::<serde_json::Value>(&body)
        .ok()
        .and_then(|value| value["refresh_token"].as_str().map(str::to_string))
        .unwrap_or_default();
    let (status, reply) = if presented == OLD_REFRESH {
        if old_spends.fetch_add(1, Ordering::SeqCst) == 0 {
            std::thread::sleep(Duration::from_millis(300));
            (
                200,
                serde_json::json!({
                    "access_token": NEW_ACCESS,
                    "refresh_token": NEW_REFRESH,
                    "expires_in": 3600,
                    "scope": "user:inference user:profile",
                }),
            )
        } else {
            (400, serde_json::json!({ "error": "invalid_grant" }))
        }
    } else {
        (400, serde_json::json!({ "error": "invalid_grant" }))
    };
    let text = reply.to_string();
    let response = format!(
        "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}",
        text.len()
    );
    let _ = stream.write_all(response.as_bytes());
}

/// Child body. Under the parent test this waits for the start signal, runs one
/// refresh against the loopback endpoint, and writes its outcome. Without
/// `CHILD_ENV` it does nothing.
#[test]
fn claude_refresh_race_child() {
    let Some(dir) = std::env::var_os(CHILD_ENV) else {
        return;
    };
    let dir = PathBuf::from(dir);
    assert!(
        wait_for_file(&dir.join("go"), Duration::from_secs(30)),
        "start signal never arrived"
    );
    let url = std::fs::read_to_string(dir.join("url")).unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let outcome = match runtime.block_on(refresh_claude_tokens_for_account_at(
        url.trim(),
        OLD_REFRESH,
        LABEL,
    )) {
        Ok(tokens) => format!("ok {}", tokens.access_token),
        Err(err) => format!("err {err:#}"),
    };
    std::fs::write(dir.join(format!("out-{}", std::process::id())), outcome).unwrap();
}

#[test]
fn claude_refresh_across_processes_spends_the_refresh_token_once() {
    if std::env::var_os(CHILD_ENV).is_some() {
        return;
    }
    let _lock = crate::storage::lock_test_env();
    let temp = tempfile::TempDir::new().unwrap();
    let store = temp.path().join("shared").join("auth.json");
    std::fs::create_dir_all(store.parent().unwrap()).unwrap();
    let _store_env = EnvVarGuard::set("JCODE_AUTH_FILE", &store);

    // An expired access token, so every process has to refresh.
    let expired = crate::auth::claude::AnthropicAccount {
        label: LABEL.to_string(),
        access: "at-old".to_string(),
        refresh: OLD_REFRESH.to_string(),
        expires: chrono::Utc::now().timestamp_millis() - 60_000,
        email: None,
        subscription_type: Some("max".to_string()),
        scopes: vec!["user:inference".to_string()],
    };
    std::fs::write(
        &store,
        serde_json::json!({ "anthropic_accounts": [expired] }).to_string(),
    )
    .unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/v1/oauth/token", listener.local_addr().unwrap());
    let stop = Arc::new(AtomicBool::new(false));
    let old_spends = Arc::new(AtomicUsize::new(0));
    let server = {
        let stop = Arc::clone(&stop);
        let old_spends = Arc::clone(&old_spends);
        std::thread::spawn(move || serve_token_endpoint(listener, stop, old_spends))
    };

    let dir = temp.path().join("race");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("url"), &url).unwrap();
    let exe = std::env::current_exe().unwrap();
    let children: Vec<_> = (0..CHILDREN)
        .map(|index| {
            Command::new(&exe)
                .args(["claude_refresh_race_child", "--test-threads=1"])
                .env(CHILD_ENV, &dir)
                .env("JCODE_HOME", temp.path().join(format!("home-{index}")))
                .env("JCODE_AUTH_FILE", &store)
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()
                .unwrap()
        })
        .collect();
    std::fs::write(dir.join("go"), "").unwrap();
    let outputs: Vec<_> = children
        .into_iter()
        .map(|child| child.wait_with_output().unwrap())
        .collect();
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();
    for output in &outputs {
        assert!(
            output.status.success(),
            "child failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    let mut outcomes: Vec<String> = std::fs::read_dir(&dir)
        .unwrap()
        .filter_map(|entry| entry.ok())
        .filter(|entry| entry.file_name().to_string_lossy().starts_with("out-"))
        .map(|entry| std::fs::read_to_string(entry.path()).unwrap())
        .collect();
    outcomes.sort();
    let spends = old_spends.load(Ordering::SeqCst);
    assert_eq!(
        spends, 1,
        "processes sharing one store spent the same refresh token {spends} times; outcomes: {outcomes:?}"
    );
    assert_eq!(
        outcomes,
        vec![format!("ok {NEW_ACCESS}"); CHILDREN],
        "every process must end with the rotated token"
    );
    let stored: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&store).unwrap()).unwrap();
    assert_eq!(
        stored["anthropic_accounts"][0]["refresh"].as_str(),
        Some(NEW_REFRESH),
        "the rotated refresh token must be the one on disk"
    );
}
