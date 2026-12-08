use super::*;

/// Isolated credential store for one test. Extra vars are cleared so a real
/// login in the developer's environment cannot leak into the assertions.
struct ReloadSandbox {
    _home: tempfile::TempDir,
    previous_home: Option<std::ffi::OsString>,
    previous_runtime: Option<std::ffi::OsString>,
    previous_account: Option<String>,
}

impl ReloadSandbox {
    fn new() -> Self {
        let home = tempfile::tempdir().unwrap();
        let previous_home = std::env::var_os("JCODE_HOME");
        let previous_runtime = std::env::var_os("JCODE_RUNTIME_PROVIDER");
        let previous_account = auth::claude::get_active_account_override();
        jcode_base::env::set_var("JCODE_HOME", home.path());
        jcode_base::env::set_var("JCODE_RUNTIME_PROVIDER", "claude-oauth");
        auth::claude::set_active_account_override(None);
        Self {
            _home: home,
            previous_home,
            previous_runtime,
            previous_account,
        }
    }
}

impl Drop for ReloadSandbox {
    fn drop(&mut self) {
        auth::claude::set_active_account_override(self.previous_account.take());
        for (key, value) in [
            ("JCODE_HOME", self.previous_home.take()),
            ("JCODE_RUNTIME_PROVIDER", self.previous_runtime.take()),
        ] {
            match value {
                Some(value) => jcode_base::env::set_var(key, value),
                None => jcode_base::env::remove_var(key),
            }
        }
    }
}

/// Store an account the way `jcode login` or another process's refresh would:
/// written by a separate store update, not through this provider.
fn save_account(label: &str, token: &str, refresh: &str) -> String {
    auth::claude::upsert_account(auth::claude::AnthropicAccount {
        label: label.into(),
        access: token.into(),
        refresh: refresh.into(),
        expires: chrono::Utc::now().timestamp_millis() + 3_600_000,
        email: None,
        subscription_type: Some("max".into()),
        scopes: vec!["user:inference".into()],
    })
    .unwrap()
}

/// A session that never bound an account label (Polianka runs `--provider auto`)
/// must still see a token another process stored: caching a decision is fine,
/// caching it past a store rewrite is the bug.
#[tokio::test]
#[allow(clippy::await_holding_lock)]
async fn unbound_provider_picks_up_token_stored_by_another_process() {
    let _lock = jcode_base::storage::lock_test_env();
    let _sandbox = ReloadSandbox::new();
    let label = save_account("reload-otter", "access-a", "refresh-a");
    let provider = AnthropicProvider::new();
    provider
        .set_credential_mode(AnthropicCredentialMode::OAuth)
        .unwrap();
    assert_eq!(
        provider.oauth_account_label(),
        None,
        "test wants no binding"
    );
    assert_eq!(provider.get_access_token().await.unwrap().0, "access-a");

    // `jcode login claude` in another process while this provider is alive.
    save_account(&label, "access-b-second-login", "refresh-b-second-login");

    assert_eq!(
        provider.get_access_token().await.unwrap().0,
        "access-b-second-login"
    );
}

/// The 401 path: the server rejected access-a, and the store already holds the
/// login that superseded it. Adopting that token must not spend a refresh (a
/// refresh with the stale token is what produced `invalid_grant`), and the
/// recovered token must be cached for the retry and for later requests.
#[tokio::test]
#[allow(clippy::await_holding_lock)]
async fn auth_error_adopts_token_stored_by_another_process() {
    let _lock = jcode_base::storage::lock_test_env();
    let _sandbox = ReloadSandbox::new();
    let label = save_account("reload-fox", "access-a", "refresh-a");
    let provider = AnthropicProvider::new();
    provider
        .set_credential_mode(AnthropicCredentialMode::OAuth)
        .unwrap();
    assert_eq!(provider.get_access_token().await.unwrap().0, "access-a");

    save_account(&label, "access-b-login", "refresh-b-login");

    // No network: a refresh here would have to reach Anthropic and would fail,
    // so returning the stored token proves the store was consulted first.
    let recovered = reload_or_refresh_oauth_token(
        Arc::clone(&provider.credentials),
        &provider.oauth_refresh_label(),
        "access-a",
    )
    .await
    .unwrap();
    assert_eq!(recovered, "access-b-login");

    // Cached, with the store's stamp, so the retry and later turns reuse it.
    assert_eq!(
        provider.get_access_token().await.unwrap().0,
        "access-b-login"
    );
}

/// A token the server did not just reject and that is still fresh must not be
/// replaced by the fallback wrapper's store read either.
#[tokio::test]
#[allow(clippy::await_holding_lock)]
async fn forced_refresh_left_alone_when_the_store_matches_the_cache() {
    let _lock = jcode_base::storage::lock_test_env();
    let _sandbox = ReloadSandbox::new();
    let label = save_account("reload-work", "access-a", "refresh-a");
    let provider = AnthropicProvider::new();
    provider
        .set_credential_mode(AnthropicCredentialMode::OAuth)
        .unwrap();
    assert_eq!(provider.get_access_token().await.unwrap().0, "access-a");

    // Rotation committed by another process is picked up by the wrapper too.
    save_account(&label, "access-rotated", "refresh-rotated");
    let token = force_refresh_oauth_token(
        Arc::clone(&provider.credentials),
        &provider.oauth_refresh_label(),
    )
    .await
    .unwrap();
    assert_eq!(token, "access-rotated");
}
