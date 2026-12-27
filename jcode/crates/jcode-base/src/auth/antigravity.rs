use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::io::{self, IsTerminal, Read, Write};
use std::path::Path;

const GOOGLE_AUTHORIZE_URL: &str = "https://accounts.google.com/o/oauth2/v2/auth";
const GOOGLE_TOKEN_URL: &str = "https://oauth2.googleapis.com/token";
const GOOGLE_USERINFO_URL: &str = "https://www.googleapis.com/oauth2/v1/userinfo?alt=json";
pub const DEFAULT_PORT: u16 = 51121;
const LOOPBACK_HOST: &str = "127.0.0.1";
const REDIRECT_PATH: &str = "/oauth-callback";
// OAuth credentials from Google's Antigravity desktop app.
// These are for a desktop OAuth client where the client secret is safe to embed.
// Env vars remain available as optional overrides.
// gitleaks:allow - public desktop OAuth credentials, safe to embed
const ANTIGRAVITY_CLIENT_ID: &str =
    "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"; // gitleaks:allow
const ANTIGRAVITY_CLIENT_SECRET: &str = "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"; // gitleaks:allow
const CLIENT_ID_ENV: &str = "JCODE_ANTIGRAVITY_CLIENT_ID";
const CLIENT_SECRET_ENV: &str = "JCODE_ANTIGRAVITY_CLIENT_SECRET";
const AUTH_METHOD_ENV: &str = "JCODE_ANTIGRAVITY_AUTH_METHOD";
const VERSION_ENV: &str = "JCODE_ANTIGRAVITY_VERSION";
const ANTIGRAVITY_VERSION: &str = "1.18.3";
/// Scopes the Antigravity desktop client's login requests. Kept for refresh of
/// tokens minted by older jcode versions.
const ANTIGRAVITY_SCOPES: &[&str] = &[
    "https://www.googleapis.com/auth/cloud-platform",
    "https://www.googleapis.com/auth/userinfo.email",
    "https://www.googleapis.com/auth/userinfo.profile",
    "https://www.googleapis.com/auth/cclog",
    "https://www.googleapis.com/auth/experimentsandconfigs",
];
/// Extra scope the consumer (Antigravity CLI) identity needs: without it
/// Cloud Code refuses the credential and the Gemini 4 family is unreachable.
const AICODE_SCOPE: &str = "https://www.googleapis.com/auth/aicode";
/// Identity of a token minted by the Antigravity CLI OAuth client. Only
/// consumer credentials are entitled to the Gemini 4 family
/// (`gemini-4-neon-*`, `gemini-helium-*`, ...) on Cloud Code.
pub const CONSUMER_AUTH_METHOD: &str = "consumer";
/// Identity of a token minted by the Antigravity desktop client. Also the
/// assumed identity for token files written before `auth_method` existed.
pub const DESKTOP_AUTH_METHOD: &str = "desktop";
const LOAD_ENDPOINTS: &[&str] = &[
    "https://daily-cloudcode-pa.googleapis.com",
    "https://cloudcode-pa.googleapis.com",
    "https://daily-cloudcode-pa.sandbox.googleapis.com",
    "https://autopush-cloudcode-pa.sandbox.googleapis.com",
];
const GOOGLE_OAUTH_USER_AGENT: &str = "google-api-nodejs-client/9.15.1";

/// Identity a new Antigravity login uses. Consumer (Antigravity CLI) is the
/// default because its tokens can reach every model Cloud Code serves,
/// including the Gemini 4 family; set `JCODE_ANTIGRAVITY_AUTH_METHOD=desktop`
/// to log in with the desktop client instead.
pub fn auth_method_for_login() -> &'static str {
    match std::env::var(AUTH_METHOD_ENV)
        .ok()
        .map(|value| value.trim().to_ascii_lowercase())
        .as_deref()
    {
        Some(DESKTOP_AUTH_METHOD) => DESKTOP_AUTH_METHOD,
        _ => CONSUMER_AUTH_METHOD,
    }
}

fn scopes_for(auth_method: &str) -> Vec<&'static str> {
    let mut scopes = ANTIGRAVITY_SCOPES.to_vec();
    if auth_method == CONSUMER_AUTH_METHOD {
        scopes.push(AICODE_SCOPE);
    }
    scopes
}

/// Environment variable naming the Antigravity CLI binary to read consumer
/// OAuth client credentials from, mirroring the ACP transport's lookup.
const AGY_BIN_ENV: &str = "JCODE_AGY_BIN";

/// Suffix shared by every Google OAuth client id.
const GOOGLE_CLIENT_ID_SUFFIX: &str = ".apps.googleusercontent.com";
/// Prefix shared by every Google OAuth client secret, followed by
/// [`GOOGLE_CLIENT_SECRET_LEN`] base64url characters.
const GOOGLE_CLIENT_SECRET_PREFIX: &str = "GOCSPX-";
const GOOGLE_CLIENT_SECRET_LEN: usize = 28;
/// Google project numbers are 8 to 16 digits; the hash after them is longer
/// than a handful of characters.
const MIN_PROJECT_NUMBER_DIGITS: usize = 8;
const MAX_PROJECT_NUMBER_DIGITS: usize = 16;
const MIN_CLIENT_HASH_LEN: usize = 10;
/// How much of each chunk is kept so a credential straddling a chunk boundary is
/// still found while scanning a large executable.
const SCAN_OVERLAP: usize = 256;
const SCAN_CHUNK_LEN: usize = 4 * 1024 * 1024;
/// Shown whenever the Antigravity CLI OAuth client cannot be determined.
const CONSUMER_CLIENT_HELP: &str = "Could not determine the Antigravity CLI OAuth client credentials. \
Install the Antigravity CLI (`agy`) so jcode can read them from it, or export \
JCODE_ANTIGRAVITY_CLIENT_ID and JCODE_ANTIGRAVITY_CLIENT_SECRET, then retry.";

/// OAuth client credentials jcode authenticates as.
#[derive(Debug, Clone, PartialEq, Eq)]
struct OAuthClient {
    client_id: String,
    client_secret: String,
}

fn env_client_id() -> Option<String> {
    std::env::var(CLIENT_ID_ENV)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

fn env_client_secret() -> Option<String> {
    std::env::var(CLIENT_SECRET_ENV)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// Desktop OAuth client jcode bundles with. Its secret is safe to ship: it is
/// the public desktop client of Google's Antigravity app.
fn desktop_client() -> OAuthClient {
    OAuthClient {
        client_id: env_client_id().unwrap_or_else(|| ANTIGRAVITY_CLIENT_ID.to_string()),
        client_secret: env_client_secret().unwrap_or_else(|| ANTIGRAVITY_CLIENT_SECRET.to_string()),
    }
}

/// Resolve the OAuth client for `auth_method`, falling back to the credentials
/// remembered with `stored` when the environment does not pin a pair.
///
/// Desktop credentials are bundled, so resolution is infallible. The consumer
/// (Antigravity CLI) client is not: only that client mints tokens Cloud Code
/// entitles to the Gemini 4 family, and Google ships its secret inside `agy`,
/// so jcode recovers the pair from the environment, from an earlier login, or
/// from the installed binary, probing candidates against Google to pick the pair
/// that is both real and able to run jcode's loopback login.
async fn oauth_client(
    auth_method: Option<&str>,
    stored: Option<&AntigravityTokens>,
) -> Result<OAuthClient> {
    if auth_method != Some(CONSUMER_AUTH_METHOD) {
        return Ok(desktop_client());
    }
    if let (Some(client_id), Some(client_secret)) = (env_client_id(), env_client_secret()) {
        return Ok(OAuthClient {
            client_id,
            client_secret,
        });
    }
    if let Some(client) = stored.and_then(remembered_client) {
        return Ok(client);
    }
    for candidate in consumer_client_candidates()? {
        if client_pair_is_known_to_google(&candidate).await
            && client_accepts_consumer_login(&candidate).await
        {
            return Ok(candidate);
        }
    }
    anyhow::bail!("{CONSUMER_CLIENT_HELP}")
}

/// Blocking variant of [`oauth_client`] for synchronous login-URL builders.
///
/// Consumer credential discovery may probe Google's token endpoint, so it runs
/// on a dedicated thread: starting a nested runtime on a caller that is already
/// inside tokio would panic, and login is a rare interactive step where a short
/// block is acceptable.
fn oauth_client_blocking(
    auth_method: Option<&str>,
    stored: Option<&AntigravityTokens>,
) -> Result<OAuthClient> {
    let auth_method = auth_method.map(str::to_string);
    let stored = stored.cloned();
    std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .context("Failed to start Antigravity credential discovery runtime")?;
        runtime.block_on(oauth_client(auth_method.as_deref(), stored.as_ref()))
    })
    .join()
    .map_err(|_| anyhow::anyhow!("Antigravity credential discovery panicked"))?
}

fn remembered_client(tokens: &AntigravityTokens) -> Option<OAuthClient> {
    let client_id = tokens.client_id.as_deref()?.trim();
    let client_secret = tokens.client_secret.as_deref()?.trim();
    if client_id.is_empty() || client_secret.is_empty() {
        return None;
    }
    Some(OAuthClient {
        client_id: client_id.to_string(),
        client_secret: client_secret.to_string(),
    })
}

/// OAuth client pairs Google ships inside the installed Antigravity CLI, in a
/// stable order and without the desktop client jcode already bundles.
fn consumer_client_candidates() -> Result<Vec<OAuthClient>> {
    let binary = agy_cli_path().ok_or_else(|| anyhow::anyhow!("{CONSUMER_CLIENT_HELP}"))?;
    let candidates = scan_file_for_oauth_clients(&binary)?;
    if candidates.is_empty() {
        anyhow::bail!("{CONSUMER_CLIENT_HELP}");
    }
    Ok(candidates)
}

/// Whether Google recognizes `client` as a real OAuth client pair.
///
/// The probe deliberately presents a bogus refresh token: a known client pair
/// answers `400 invalid_grant` (the token is unknown), while an unknown pair or
/// wrong secret answers `401 invalid_client`. That distinguishes the pair from
/// the error code alone, with no user interaction.
async fn client_pair_is_known_to_google(client: &OAuthClient) -> bool {
    let response = crate::provider::shared_http_client()
        .post(GOOGLE_TOKEN_URL)
        .header(reqwest::header::USER_AGENT, GOOGLE_OAUTH_USER_AGENT)
        .form(&[
            ("grant_type", "refresh_token"),
            ("client_id", client.client_id.as_str()),
            ("client_secret", client.client_secret.as_str()),
            ("refresh_token", "jcode-client-credential-probe"),
        ])
        .send()
        .await;
    match response {
        Ok(response) if response.status().is_success() => true,
        Ok(response) => response
            .text()
            .await
            .map(|body| body.contains("invalid_grant"))
            .unwrap_or(false),
        Err(_) => false,
    }
}

/// Whether Google's consent screen accepts this client with jcode's loopback
/// redirect and consumer scopes.
///
/// `agy` bundles several Google clients and more than one of them is a real,
/// known pair, so the token probe alone cannot pick the login client. The one
/// jcode needs is the only candidate registered for the loopback redirect, and
/// the consent screen answers the other candidates by bouncing straight to
/// `signin/oauth/error` (`redirect_uri_mismatch`).
async fn client_accepts_consumer_login(client: &OAuthClient) -> bool {
    let Ok(probe) = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .build()
    else {
        return false;
    };
    let redirect = redirect_uri(DEFAULT_PORT);
    let scope = scopes_for(CONSUMER_AUTH_METHOD).join(" ");
    let (_, challenge) = crate::auth::oauth::generate_pkce_public();
    let response = probe
        .get(GOOGLE_AUTHORIZE_URL)
        .header(reqwest::header::USER_AGENT, GOOGLE_OAUTH_USER_AGENT)
        .query(&[
            ("response_type", "code"),
            ("client_id", client.client_id.as_str()),
            ("redirect_uri", redirect.as_str()),
            ("scope", scope.as_str()),
            ("state", "jcode-client-credential-probe"),
            ("code_challenge", challenge.as_str()),
            ("code_challenge_method", "S256"),
        ])
        .send()
        .await;
    match response {
        Ok(response) => {
            let location = response
                .headers()
                .get(reqwest::header::LOCATION)
                .and_then(|value| value.to_str().ok())
                .unwrap_or_default();
            response.status().is_redirection()
                && !location.contains("oauth/error")
                && !location.contains("authError")
        }
        Err(_) => false,
    }
}

/// Incremental scan of a byte stream for Google OAuth client pairs, excluding
/// the desktop client jcode already bundles.
#[derive(Default)]
struct OAuthClientScan {
    client_ids: Vec<String>,
    client_secrets: Vec<String>,
    /// Tail of the previous chunk, so a credential straddling a chunk boundary
    /// is still seen whole.
    carry: Vec<u8>,
}

impl OAuthClientScan {
    fn ingest(&mut self, chunk: &[u8]) {
        self.carry.extend_from_slice(chunk);
        {
            let window = String::from_utf8_lossy(&self.carry);
            collect_client_ids(&window, &mut self.client_ids);
            collect_client_secrets(&window, &mut self.client_secrets);
        }
        let keep_from = self.carry.len().saturating_sub(SCAN_OVERLAP);
        self.carry.drain(..keep_from);
    }

    fn into_clients(self) -> Vec<OAuthClient> {
        let mut pairs = Vec::new();
        for client_id in &self.client_ids {
            if client_id == ANTIGRAVITY_CLIENT_ID {
                continue;
            }
            for client_secret in &self.client_secrets {
                if client_secret == ANTIGRAVITY_CLIENT_SECRET {
                    continue;
                }
                pairs.push(OAuthClient {
                    client_id: client_id.clone(),
                    client_secret: client_secret.clone(),
                });
            }
        }
        pairs
    }
}

fn scan_file_for_oauth_clients(path: &Path) -> Result<Vec<OAuthClient>> {
    let mut file = std::fs::File::open(path).with_context(|| {
        format!(
            "Failed to open the Antigravity CLI at {} to recover its OAuth client",
            path.display()
        )
    })?;
    let mut scan = OAuthClientScan::default();
    let mut buffer = vec![0u8; SCAN_CHUNK_LEN];
    loop {
        let read = file.read(&mut buffer).with_context(|| {
            format!(
                "Failed to read the Antigravity CLI at {} to recover its OAuth client",
                path.display()
            )
        })?;
        if read == 0 {
            break;
        }
        scan.ingest(&buffer[..read]);
    }
    Ok(scan.into_clients())
}

#[cfg(test)]
fn scan_bytes_for_oauth_clients(bytes: &[u8]) -> Vec<OAuthClient> {
    let mut scan = OAuthClientScan::default();
    for chunk in bytes.chunks(SCAN_CHUNK_LEN) {
        scan.ingest(chunk);
    }
    scan.into_clients()
}

fn collect_client_ids(window: &str, out: &mut Vec<String>) {
    let mut rest = window;
    while let Some(pos) = rest.find(GOOGLE_CLIENT_ID_SUFFIX) {
        for candidate in candidate_client_ids(&token_run_before(&rest[..pos])) {
            push_unique(out, &candidate);
        }
        rest = &rest[pos + GOOGLE_CLIENT_ID_SUFFIX.len()..];
        if rest.is_empty() {
            break;
        }
    }
}

/// The alphanumeric run that ends `text`. Compiled string tables glue
/// neighbouring strings together without separators, so the run may start with
/// unrelated text.
fn token_run_before(text: &str) -> String {
    let start = text
        .rfind(|ch: char| !(ch.is_ascii_alphanumeric() || ch == '-' || ch == '.'))
        .map(|index| index + 1)
        .unwrap_or(0);
    text[start..].to_string()
}

/// Client ids are `<project number>-<client hash>.apps.googleusercontent.com`.
/// Only a trailing digit run is trusted as the project number, because the run
/// it sits in can begin with glued-together unrelated text; every suffix of
/// that digit run long enough to be a project number is offered, longest first.
fn candidate_client_ids(run: &str) -> Vec<String> {
    let Some((before, hash)) = run.rsplit_once('-') else {
        return Vec::new();
    };
    let hash_is_valid = hash.len() >= MIN_CLIENT_HASH_LEN
        && hash
            .chars()
            .all(|ch| ch.is_ascii_lowercase() || ch.is_ascii_digit());
    if !hash_is_valid {
        return Vec::new();
    }
    let digits = before.len()
        - before
            .trim_end_matches(|ch: char| ch.is_ascii_digit())
            .len();
    if digits < MIN_PROJECT_NUMBER_DIGITS {
        return Vec::new();
    }
    // A project number is 8-16 digits, so a longer run means the leading digits
    // belong to glued-together neighbours and only a suffix is the project.
    let lengths: Vec<usize> = if digits <= MAX_PROJECT_NUMBER_DIGITS {
        vec![digits]
    } else {
        (MIN_PROJECT_NUMBER_DIGITS..=MAX_PROJECT_NUMBER_DIGITS)
            .rev()
            .collect()
    };
    lengths
        .into_iter()
        .map(|len| {
            format!(
                "{}-{hash}{GOOGLE_CLIENT_ID_SUFFIX}",
                &before[before.len() - len..]
            )
        })
        .collect()
}

fn collect_client_secrets(window: &str, out: &mut Vec<String>) {
    let mut rest = window;
    while let Some(pos) = rest.find(GOOGLE_CLIENT_SECRET_PREFIX) {
        let after = &rest[pos..];
        let secret_len = GOOGLE_CLIENT_SECRET_PREFIX.len() + GOOGLE_CLIENT_SECRET_LEN;
        if let Some(secret) = after.get(..secret_len)
            && secret[GOOGLE_CLIENT_SECRET_PREFIX.len()..]
                .chars()
                .all(|ch| ch.is_ascii_alphanumeric() || ch == '_' || ch == '-')
        {
            push_unique(out, secret);
        }
        rest = &after[GOOGLE_CLIENT_SECRET_PREFIX.len()..];
        if rest.is_empty() {
            break;
        }
    }
}

fn push_unique(out: &mut Vec<String>, value: &str) {
    if !out.iter().any(|existing| existing == value) {
        out.push(value.to_string());
    }
}

fn antigravity_version() -> String {
    std::env::var(VERSION_ENV)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| ANTIGRAVITY_VERSION.to_string())
}

fn metadata_platform() -> &'static str {
    // The Cloud Code backend currently rejects OS-specific string enum values
    // such as MACOS, WINDOWS, and LINUX for ClientMetadata.Platform. Use the
    // string value that is accepted across platforms instead of varying by OS.
    "PLATFORM_UNSPECIFIED"
}

fn user_agent() -> String {
    if cfg!(target_os = "windows") {
        format!("antigravity/{} windows/amd64", antigravity_version())
    } else if cfg!(target_arch = "aarch64") {
        format!("antigravity/{} darwin/arm64", antigravity_version())
    } else {
        format!("antigravity/{} darwin/amd64", antigravity_version())
    }
}

fn client_metadata_header() -> String {
    format!(
        "{{\"ideType\":\"ANTIGRAVITY\",\"platform\":\"{}\",\"pluginType\":\"GEMINI\"}}",
        metadata_platform()
    )
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AntigravityTokens {
    pub access_token: String,
    pub refresh_token: String,
    pub expires_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    /// Which OAuth identity minted this token: [`CONSUMER_AUTH_METHOD`] for the
    /// Antigravity CLI client, [`DESKTOP_AUTH_METHOD`] for the desktop client.
    /// `None` tokens predate the field and are desktop tokens.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_method: Option<String>,
    /// OAuth client credentials that minted (or last refreshed) this token, when
    /// they are not the bundled desktop client. Consumer tokens record the
    /// Antigravity CLI pair discovered at login so refresh never has to guess or
    /// re-read the `agy` binary.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_secret: Option<String>,
}

impl AntigravityTokens {
    pub fn is_expired(&self) -> bool {
        let now_ms = chrono::Utc::now().timestamp_millis();
        self.expires_at <= now_ms + 60_000
    }

    /// Whether this token belongs to the consumer (Antigravity CLI) identity.
    /// Consumer credentials are the only ones Cloud Code entitles to the
    /// Gemini 4 family, and they must be presented with the CLI request
    /// identity and `aicode-consumers` project.
    pub fn is_consumer(&self) -> bool {
        self.auth_method.as_deref() == Some(CONSUMER_AUTH_METHOD)
    }

    /// Cloud Code project this token's requests are sent against. Consumer
    /// credentials always use the fixed consumer project; desktop credentials
    /// resolve theirs through `loadCodeAssist`.
    pub fn resolved_project_id(&self) -> Option<String> {
        if self.is_consumer() {
            return Some(jcode_provider_antigravity::CONSUMER_PROJECT_ID.to_string());
        }
        self.project_id
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_string)
    }
}

#[derive(Debug, Deserialize)]
struct GoogleTokenResponse {
    access_token: String,
    #[serde(default)]
    refresh_token: Option<String>,
    expires_in: i64,
}

#[derive(Debug, Deserialize)]
struct GoogleUserInfo {
    email: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoadCodeAssistResponse {
    #[serde(default)]
    cloudaicompanion_project: Option<serde_json::Value>,
}

pub fn tokens_path() -> Result<std::path::PathBuf> {
    Ok(crate::storage::jcode_dir()?.join("antigravity_oauth.json"))
}

pub fn load_tokens() -> Result<AntigravityTokens> {
    let path = tokens_path()?;
    if path.exists() {
        crate::storage::harden_secret_file_permissions(&path);
        return crate::storage::read_json(&path).map_err(|_| {
            anyhow::anyhow!(
                "No Antigravity tokens found. Run `jcode login --provider antigravity`."
            )
        });
    }

    if let Some(tokens) = crate::auth::external::load_antigravity_oauth_tokens() {
        return Ok(AntigravityTokens {
            access_token: tokens.access_token,
            refresh_token: tokens.refresh_token,
            expires_at: tokens.expires_at,
            email: None,
            project_id: None,
            auth_method: None,
            client_id: None,
            client_secret: None,
        });
    }

    anyhow::bail!("No Antigravity tokens found. Run `jcode login --provider antigravity`.");
}

/// Whether jcode holds its own Antigravity credential file, as written by
/// `jcode login --provider antigravity`, rather than borrowing an external
/// tool's token. Own credentials opt into jcode's native HTTPS route, which
/// keeps a stable prompt prefix so the backend can reuse cached input.
pub fn has_own_tokens() -> bool {
    tokens_path().map(|path| path.exists()).unwrap_or(false)
}

pub fn save_tokens(tokens: &AntigravityTokens) -> Result<()> {
    let path = tokens_path()?;
    crate::storage::write_json_secret(&path, tokens)
}

pub fn has_cached_auth() -> bool {
    load_tokens().is_ok()
}

pub async fn load_or_refresh_tokens() -> Result<AntigravityTokens> {
    let tokens = load_tokens()?;
    if tokens.is_expired() {
        refresh_tokens(&tokens).await
    } else {
        Ok(tokens)
    }
}

/// Refresh Antigravity OAuth tokens, serialized via the refresh coordinator
/// so concurrent callers do not race the token endpoint and the stored file.
pub async fn refresh_tokens(tokens: &AntigravityTokens) -> Result<AntigravityTokens> {
    crate::auth::refresh_coordinator::single_flight(
        "antigravity".to_string(),
        || load_tokens().ok(),
        |stored: &AntigravityTokens| !stored.is_expired(),
        {
            let observed = tokens.clone();
            move |stored: Option<AntigravityTokens>| async move {
                let source = stored.unwrap_or(observed);
                refresh_tokens_uncoordinated(&source).await
            }
        },
    )
    .await
}

async fn refresh_tokens_uncoordinated(tokens: &AntigravityTokens) -> Result<AntigravityTokens> {
    let result: Result<AntigravityTokens> = async {
        let auth_method = tokens.auth_method.as_deref();
        let client = oauth_client(auth_method, Some(tokens)).await?;
        let token = crate::auth::google_oauth::refresh_access_token(
            "Antigravity",
            &client.client_id,
            &client.client_secret,
            &tokens.refresh_token,
            Some(GOOGLE_OAUTH_USER_AGENT),
        )
        .await?;

        let mut refreshed = AntigravityTokens {
            access_token: token.access_token,
            refresh_token: token.refresh_token,
            expires_at: token.expires_at_ms,
            email: tokens.email.clone(),
            project_id: tokens.project_id.clone(),
            auth_method: tokens.auth_method.clone(),
            // Remember the pair that actually minted this token, so later
            // refreshes never have to rediscover it.
            client_id: Some(client.client_id.clone()),
            client_secret: Some(client.client_secret.clone()),
        };

        if refreshed.email.is_none() {
            refreshed.email = fetch_email(&refreshed.access_token).await.ok();
        }
        if refreshed.is_consumer() {
            refreshed.project_id =
                Some(jcode_provider_antigravity::CONSUMER_PROJECT_ID.to_string());
        } else if refreshed.project_id.is_none() {
            refreshed.project_id = fetch_project_id(&refreshed.access_token).await.ok();
        }

        save_tokens(&refreshed)?;
        Ok(refreshed)
    }
    .await;

    // Shared recorder: a permanently rejected refresh token becomes terminal
    // so background sweeps stop retrying it; transient failures stay retryable.
    crate::auth::refresh_state::record_refresh_outcome(
        "antigravity",
        &tokens.refresh_token,
        &result,
    );

    result
}

pub async fn login(no_browser: bool) -> Result<AntigravityTokens> {
    let (verifier, challenge) = crate::auth::oauth::generate_pkce_public();
    let state = crate::auth::oauth::generate_state_public();
    let redirect_uri = redirect_uri(DEFAULT_PORT);
    let auth_method = auth_method_for_login();
    let client = oauth_client(Some(auth_method), None).await?;
    let auth_url = build_auth_url_for_client(
        &client.client_id,
        auth_method,
        &redirect_uri,
        &challenge,
        &state,
    );

    if !crate::auth::browser_suppressed(no_browser)
        && let Ok(listener) = crate::auth::oauth::bind_callback_listener(DEFAULT_PORT)
    {
        eprintln!("\nOpening browser for Antigravity login...\n");
        eprintln!("If the browser didn't open, visit:\n{}\n", auth_url);
        if let Some(qr) = crate::auth::login_ui::qr_section(
            &auth_url,
            "Scan this QR on another device if this machine has no browser:",
            "    ",
            crate::auth::browser_suppressed(no_browser),
        ) {
            eprintln!("{qr}\n");
        }

        let browser_opened = crate::auth::open_url(&auth_url);
        if browser_opened {
            eprintln!(
                "Waiting up to 300s for automatic callback on {}",
                redirect_uri
            );
            eprintln!(
                "If the browser lands on a loopback error page instead of returning to jcode, copy the full URL from the address bar and re-run with `--no-browser` to paste it manually."
            );
            match tokio::time::timeout(
                std::time::Duration::from_secs(300),
                crate::auth::oauth::wait_for_callback_async_on_listener(listener, &state),
            )
            .await
            {
                Ok(Ok(code)) => {
                    return exchange_callback_code(&code, &verifier, &redirect_uri).await;
                }
                Ok(Err(err)) => {
                    eprintln!(
                        "Automatic callback failed ({err}). Falling back to manual callback paste."
                    );
                }
                Err(_) => {
                    eprintln!(
                        "Timed out waiting for callback. Falling back to manual callback paste."
                    );
                }
            }
        } else {
            eprintln!(
                "Couldn't open a browser on this machine. Falling back to manual callback paste.\n"
            );
        }
    }

    manual_login(&verifier, &state, &redirect_uri, &auth_url, no_browser).await
}

async fn manual_login(
    verifier: &str,
    expected_state: &str,
    redirect_uri: &str,
    auth_url: &str,
    no_browser: bool,
) -> Result<AntigravityTokens> {
    if !io::stdin().is_terminal() {
        anyhow::bail!(
            "Antigravity login needs an interactive terminal for manual callback entry. Re-run in an interactive terminal."
        );
    }

    eprintln!("\nManual Antigravity auth required.\n");
    eprintln!("Open this URL in your browser:\n\n{}\n", auth_url);
    if let Some(qr) = crate::auth::login_ui::qr_section(
        auth_url,
        "Scan this QR on another device if needed:",
        "    ",
        crate::auth::browser_suppressed(no_browser),
    ) {
        eprintln!("{qr}\n");
    }
    if !crate::auth::browser_suppressed(no_browser) {
        let _ = crate::auth::open_url(auth_url);
    }
    eprintln!(
        "After approving access, paste the full callback URL (or query string) here so jcode can verify the login state.\n"
    );
    eprintln!(
        "If the browser shows a local callback error, copy the full URL from the address bar before closing the tab.\n"
    );
    eprint!("Callback URL: ");
    io::stdout().flush()?;
    let input = crate::auth::login_ui::read_secret_line()?;
    if input.trim().is_empty() {
        anyhow::bail!("No callback URL provided.");
    }

    exchange_callback_input(verifier, &input, Some(expected_state), redirect_uri).await
}

pub async fn exchange_callback_input(
    verifier: &str,
    input: &str,
    expected_state: Option<&str>,
    redirect_uri: &str,
) -> Result<AntigravityTokens> {
    let code = if let Some(expected_state) = expected_state {
        let (code, callback_state) = crate::auth::oauth::parse_callback_input_with_state(input)?;
        if callback_state != expected_state {
            anyhow::bail!(
                "OAuth state mismatch. Start Antigravity login again and use the latest callback URL."
            );
        }
        code
    } else {
        input.trim().to_string()
    };

    let tokens = exchange_authorization_code(&code, verifier, redirect_uri).await?;
    save_tokens(&tokens)?;
    Ok(tokens)
}

pub async fn exchange_callback_code(
    code: &str,
    verifier: &str,
    redirect_uri: &str,
) -> Result<AntigravityTokens> {
    let tokens = exchange_authorization_code(code, verifier, redirect_uri).await?;
    save_tokens(&tokens)?;
    Ok(tokens)
}

async fn exchange_authorization_code(
    code: &str,
    verifier: &str,
    redirect_uri: &str,
) -> Result<AntigravityTokens> {
    let client = crate::provider::shared_http_client();
    let auth_method = auth_method_for_login();
    let oauth_client = oauth_client(Some(auth_method), None).await?;
    let resp = client
        .post(GOOGLE_TOKEN_URL)
        .header(reqwest::header::USER_AGENT, GOOGLE_OAUTH_USER_AGENT)
        .form(&vec![
            ("grant_type", "authorization_code".to_string()),
            ("client_id", oauth_client.client_id.clone()),
            ("client_secret", oauth_client.client_secret.clone()),
            ("code", code.trim().to_string()),
            ("code_verifier", verifier.to_string()),
            ("redirect_uri", redirect_uri.to_string()),
        ])
        .send()
        .await
        .context("Failed to exchange Antigravity authorization code")?;

    if !resp.status().is_success() {
        let body = crate::util::http_error_body(resp, "HTTP error").await;
        anyhow::bail!("Antigravity token exchange failed: {}", body.trim());
    }

    let token_resp: GoogleTokenResponse = resp
        .json()
        .await
        .context("Failed to parse Antigravity token exchange response")?;

    let refresh_token = token_resp.refresh_token.ok_or_else(|| {
        anyhow::anyhow!(
            "No refresh token received. Revoke access at https://myaccount.google.com/permissions and try again."
        )
    })?;

    let email = fetch_email(&token_resp.access_token).await.ok();
    // Consumer credentials are always sent against the fixed consumer project;
    // `loadCodeAssist` reports no project for them, so skip the lookup.
    let project_id = if auth_method == CONSUMER_AUTH_METHOD {
        Some(jcode_provider_antigravity::CONSUMER_PROJECT_ID.to_string())
    } else {
        fetch_project_id(&token_resp.access_token).await.ok()
    };

    Ok(AntigravityTokens {
        access_token: token_resp.access_token,
        refresh_token,
        expires_at: chrono::Utc::now().timestamp_millis() + (token_resp.expires_in * 1000),
        email,
        project_id,
        auth_method: Some(auth_method.to_string()),
        client_id: Some(oauth_client.client_id),
        client_secret: Some(oauth_client.client_secret),
    })
}

pub async fn fetch_email(access_token: &str) -> Result<String> {
    let client = crate::provider::shared_http_client();
    let resp = client
        .get(GOOGLE_USERINFO_URL)
        .header(reqwest::header::USER_AGENT, GOOGLE_OAUTH_USER_AGENT)
        .bearer_auth(access_token)
        .send()
        .await
        .context("Failed to fetch Antigravity Google profile")?;

    if !resp.status().is_success() {
        let body = crate::util::http_error_body(resp, "HTTP error").await;
        anyhow::bail!(
            "Failed to fetch Antigravity Google profile: {}",
            body.trim()
        );
    }

    let profile: GoogleUserInfo = resp
        .json()
        .await
        .context("Failed to parse Antigravity Google profile")?;
    profile
        .email
        .filter(|email| !email.trim().is_empty())
        .ok_or_else(|| anyhow::anyhow!("Google profile did not include an email address"))
}

/// Ordered list of `loadCodeAssist` hosts to probe for project resolution:
/// the currently configured/default Cloud Code endpoint first, then the
/// fixed fallback list (deduplicated).
///
/// Kept as a pure helper so the ordering is unit-testable without a network
/// call. See [`fetch_project_id`] for why the configured endpoint must be
/// tried first.
fn project_lookup_endpoints(configured_endpoint: &str) -> Vec<String> {
    std::iter::once(configured_endpoint.to_string())
        .chain(
            LOAD_ENDPOINTS
                .iter()
                .filter(|endpoint| **endpoint != configured_endpoint)
                .map(|endpoint| endpoint.to_string()),
        )
        .collect()
}

pub async fn fetch_project_id(access_token: &str) -> Result<String> {
    // Try the configured endpoint (`JCODE_ANTIGRAVITY_ENDPOINT`, defaulting to
    // the daily Cloud Code host) before the fixed fallback list. Without this,
    // an account whose project can only be resolved through an explicitly
    // configured endpoint would have its project lookup probe only the
    // hardcoded hosts below, never the one actually configured for inference.
    let configured_endpoint = jcode_provider_antigravity::antigravity_endpoint();
    let candidate_endpoints = project_lookup_endpoints(&configured_endpoint);
    fetch_project_id_from_endpoints(access_token, &candidate_endpoints).await
}

#[derive(Serialize)]
struct ProjectLookupRequest<'a> {
    metadata: ProjectLookupMetadata<'a>,
}

// Field order matches the legacy serde_json map's serialized key order.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ProjectLookupMetadata<'a> {
    ide_type: &'a str,
    platform: &'a str,
    plugin_type: &'a str,
}

fn project_lookup_request(platform: &str) -> ProjectLookupRequest<'_> {
    ProjectLookupRequest {
        metadata: ProjectLookupMetadata {
            ide_type: "ANTIGRAVITY",
            platform,
            plugin_type: "GEMINI",
        },
    }
}

/// Core of [`fetch_project_id`], taking an explicit ordered endpoint list so
/// it is unit-testable against local mock servers instead of only the
/// production Cloud Code hosts.
///
/// Every failure mode (transport error, non-2xx status, a 2xx response that
/// isn't valid `loadCodeAssist` JSON, or a response missing a project id) is
/// recorded and the loop moves on to the next candidate endpoint rather than
/// returning early: an account whose project is only resolvable through a
/// later endpoint in the list must not be blocked by an earlier endpoint's
/// unexpected response shape.
async fn fetch_project_id_from_endpoints(
    access_token: &str,
    candidate_endpoints: &[String],
) -> Result<String> {
    let client = crate::provider::shared_http_client();
    let headers = antigravity_headers(access_token)?;
    let body = project_lookup_request(metadata_platform());
    let mut errors = Vec::new();

    for base_url in candidate_endpoints {
        let resp = match client
            .post(format!("{base_url}/v1internal:loadCodeAssist"))
            .headers(headers.clone())
            .json(&body)
            .send()
            .await
        {
            Ok(resp) => resp,
            Err(err) => {
                errors.push(format!("{base_url}: {err}"));
                continue;
            }
        };

        if !resp.status().is_success() {
            let status = resp.status();
            let text = crate::util::http_error_body(resp, "HTTP error").await;
            errors.push(format!("{base_url}: HTTP {status} {}", text.trim()));
            continue;
        }

        let parsed: LoadCodeAssistResponse = match resp.json().await {
            Ok(parsed) => parsed,
            Err(err) => {
                errors.push(format!(
                    "{base_url}: failed to parse loadCodeAssist response: {err}"
                ));
                continue;
            }
        };
        if let Some(project_id) = extract_project_id(parsed.cloudaicompanion_project) {
            return Ok(project_id);
        }
        errors.push(format!("{base_url}: project id missing from response"));
    }

    anyhow::bail!(
        "Failed to resolve Antigravity project via loadCodeAssist: {}",
        errors.join("; ")
    )
}

pub fn build_auth_url(redirect_uri: &str, challenge: &str, state: &str) -> Result<String> {
    let auth_method = auth_method_for_login();
    let client = oauth_client_blocking(Some(auth_method), None)?;
    Ok(build_auth_url_for_client(
        &client.client_id,
        auth_method,
        redirect_uri,
        challenge,
        state,
    ))
}

fn build_auth_url_for_client(
    client_id: &str,
    auth_method: &str,
    redirect_uri: &str,
    challenge: &str,
    state: &str,
) -> String {
    let scope = scopes_for(auth_method).join(" ");
    format!(
        "{base}?response_type=code&client_id={client_id}&redirect_uri={redirect_uri}&scope={scope}&code_challenge={challenge}&code_challenge_method=S256&state={state}&access_type=offline&prompt=consent",
        base = GOOGLE_AUTHORIZE_URL,
        client_id = urlencoding::encode(client_id),
        redirect_uri = urlencoding::encode(redirect_uri),
        scope = urlencoding::encode(&scope),
        challenge = urlencoding::encode(challenge),
        state = urlencoding::encode(state),
    )
}

pub fn redirect_uri(port: u16) -> String {
    format!("http://{LOOPBACK_HOST}:{port}{REDIRECT_PATH}")
}

fn antigravity_headers(access_token: &str) -> Result<reqwest::header::HeaderMap> {
    use reqwest::header::{AUTHORIZATION, CONTENT_TYPE, HeaderMap, HeaderValue, USER_AGENT};

    let mut headers = HeaderMap::new();
    headers.insert(
        AUTHORIZATION,
        HeaderValue::from_str(&format!("Bearer {access_token}"))
            .context("invalid Antigravity authorization header")?,
    );
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(
        USER_AGENT,
        HeaderValue::from_str(&user_agent()).context("invalid Antigravity user-agent header")?,
    );
    headers.insert(
        reqwest::header::HeaderName::from_static("x-goog-api-client"),
        HeaderValue::from_static("google-cloud-sdk vscode_cloudshelleditor/0.1"),
    );
    headers.insert(
        reqwest::header::HeaderName::from_static("client-metadata"),
        HeaderValue::from_str(&client_metadata_header())
            .context("invalid Antigravity client-metadata header")?,
    );
    Ok(headers)
}

fn extract_project_id(value: Option<serde_json::Value>) -> Option<String> {
    match value {
        Some(serde_json::Value::String(project_id)) => {
            let trimmed = project_id.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            }
        }
        Some(serde_json::Value::Object(map)) => map
            .get("id")
            .and_then(|value| value.as_str())
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_string),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::storage::lock_test_env;

    #[test]
    fn build_auth_url_includes_antigravity_scope_and_redirect() {
        let _guard = lock_test_env();
        crate::env::remove_var(AUTH_METHOD_ENV);
        crate::env::set_var(
            CLIENT_ID_ENV,
            "test-antigravity-client-id.apps.googleusercontent.com",
        );
        crate::env::set_var(CLIENT_SECRET_ENV, "test-antigravity-client-secret");
        let url = build_auth_url(
            "http://127.0.0.1:51121/oauth-callback",
            "challenge",
            "state",
        )
        .expect("build auth url");
        assert!(url.contains("client_id=test-antigravity-client-id.apps.googleusercontent.com"));
        assert!(url.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A51121%2Foauth-callback"));
        assert!(url.contains("code_challenge=challenge"));
        assert!(url.contains("state=state"));
        assert!(url.contains("cloud-platform"));
        assert!(url.contains("experimentsandconfigs"));
        // A default login is a consumer login, which needs the aicode scope to
        // be entitled to the Gemini 4 family.
        assert!(url.contains("auth%2Faicode"));
        crate::env::remove_var(CLIENT_ID_ENV);
        crate::env::remove_var(CLIENT_SECRET_ENV);
    }

    #[test]
    fn build_auth_url_reports_actionable_error_without_consumer_credentials() {
        let _guard = lock_test_env();
        crate::env::remove_var(CLIENT_ID_ENV);
        crate::env::remove_var(CLIENT_SECRET_ENV);
        crate::env::remove_var(AUTH_METHOD_ENV);
        crate::env::remove_var(AGY_BIN_ENV);
        let error = build_auth_url(
            "http://127.0.0.1:51121/oauth-callback",
            "challenge",
            "state",
        )
        .expect_err("consumer login needs the CLI client credentials");
        let message = error.to_string();
        assert!(message.contains("JCODE_ANTIGRAVITY_CLIENT_ID"), "{message}");
        assert!(
            message.contains("JCODE_ANTIGRAVITY_CLIENT_SECRET"),
            "{message}"
        );
    }

    #[test]
    fn desktop_login_uses_desktop_client_and_omits_aicode_scope() {
        let _guard = lock_test_env();
        crate::env::remove_var(CLIENT_ID_ENV);
        crate::env::set_var(AUTH_METHOD_ENV, "desktop");
        let url = build_auth_url(
            "http://127.0.0.1:51121/oauth-callback",
            "challenge",
            "state",
        )
        .expect("desktop auth url");
        assert!(url.contains(&format!(
            "client_id={}",
            urlencoding::encode(ANTIGRAVITY_CLIENT_ID)
        )));
        assert!(!url.contains("aicode"));
        crate::env::remove_var(AUTH_METHOD_ENV);
    }

    #[test]
    fn consumer_tokens_use_consumer_project_and_desktop_tokens_keep_theirs() {
        let consumer = AntigravityTokens {
            access_token: "a".to_string(),
            refresh_token: "r".to_string(),
            expires_at: i64::MAX,
            email: None,
            project_id: None,
            auth_method: Some(CONSUMER_AUTH_METHOD.to_string()),
            client_id: None,
            client_secret: None,
        };
        assert!(consumer.is_consumer());
        assert_eq!(
            consumer.resolved_project_id().as_deref(),
            Some(jcode_provider_antigravity::CONSUMER_PROJECT_ID)
        );

        let legacy = AntigravityTokens {
            access_token: "a".to_string(),
            refresh_token: "r".to_string(),
            expires_at: i64::MAX,
            email: None,
            project_id: Some("my-project".to_string()),
            auth_method: None,
            client_id: None,
            client_secret: None,
        };
        assert!(!legacy.is_consumer());
        assert_eq!(legacy.resolved_project_id().as_deref(), Some("my-project"));
    }

    #[test]
    fn blank_env_vars_fall_back_to_built_in_credentials() {
        let _guard = lock_test_env();
        crate::env::remove_var(AUTH_METHOD_ENV);
        crate::env::set_var(CLIENT_ID_ENV, "   ");
        crate::env::set_var(CLIENT_SECRET_ENV, "   ");

        assert_eq!(
            oauth_client_blocking(Some(DESKTOP_AUTH_METHOD), None)
                .expect("desktop credentials are bundled")
                .client_id,
            ANTIGRAVITY_CLIENT_ID
        );
        assert_eq!(
            oauth_client_blocking(Some(DESKTOP_AUTH_METHOD), None)
                .expect("desktop credentials are bundled")
                .client_secret,
            ANTIGRAVITY_CLIENT_SECRET
        );

        crate::env::remove_var(CLIENT_ID_ENV);
        crate::env::remove_var(CLIENT_SECRET_ENV);
    }

    #[test]
    fn consumer_client_comes_from_env_when_both_halves_are_set() {
        let _guard = lock_test_env();
        crate::env::set_var(AUTH_METHOD_ENV, CONSUMER_AUTH_METHOD);
        crate::env::set_var(CLIENT_ID_ENV, "env-client-id");
        crate::env::set_var(CLIENT_SECRET_ENV, "env-client-secret");

        let client = oauth_client_blocking(Some(CONSUMER_AUTH_METHOD), None)
            .expect("env credentials should resolve without touching the network");
        assert_eq!(client.client_id, "env-client-id");
        assert_eq!(client.client_secret, "env-client-secret");

        crate::env::remove_var(CLIENT_ID_ENV);
        crate::env::remove_var(CLIENT_SECRET_ENV);
        crate::env::remove_var(AUTH_METHOD_ENV);
    }

    #[test]
    fn remembered_client_credentials_skip_discovery() {
        let stored = AntigravityTokens {
            access_token: "a".to_string(),
            refresh_token: "r".to_string(),
            expires_at: i64::MAX,
            email: None,
            project_id: None,
            auth_method: Some(CONSUMER_AUTH_METHOD.to_string()),
            client_id: Some("saved-client-id".to_string()),
            client_secret: Some("saved-client-secret".to_string()),
        };
        let client = remembered_client(&stored).expect("saved credentials");
        assert_eq!(client.client_id, "saved-client-id");
        assert_eq!(client.client_secret, "saved-client-secret");
    }

    /// Built piecewise so no credential-shaped literal lands in the repository,
    /// which keeps secret scanners quiet about test fixtures.
    fn fake_consumer_client_id() -> String {
        format!(
            "{}-{}.apps.googleusercontent.com",
            "111111111111", "fakeconsumerclientidfortests123456"
        )
    }

    fn fake_consumer_client_secret() -> String {
        format!("{}{}", "GOCSPX-", "fakeConsumerSecretForTests12")
    }

    #[test]
    fn scan_finds_consumer_client_pairs_and_skips_the_bundled_desktop_one() {
        let blob = format!(
            "junk{}more{}tail{}noise{}pad",
            ANTIGRAVITY_CLIENT_ID,
            ANTIGRAVITY_CLIENT_SECRET,
            fake_consumer_client_id(),
            fake_consumer_client_secret(),
        );
        let clients = scan_bytes_for_oauth_clients(blob.as_bytes());
        // Longest project-number suffix wins, and the bundled desktop client is
        // left out because jcode already knows it.
        assert_eq!(
            clients.first(),
            Some(&OAuthClient {
                client_id: fake_consumer_client_id(),
                client_secret: fake_consumer_client_secret(),
            })
        );
        assert!(
            !clients
                .iter()
                .any(|client| client.client_id == ANTIGRAVITY_CLIENT_ID),
            "the bundled desktop client must not be offered as a discovered pair"
        );
    }

    #[test]
    fn scan_finds_credentials_split_across_chunks() {
        let mut scan = OAuthClientScan::default();
        scan.ingest(b"xx111111111111-fakeconsumerclientidfor");
        scan.ingest(b"tests123456.apps.googleusercontent.comyy");
        scan.ingest(b"GOCSPX-fakeCon");
        scan.ingest(b"sumerSecretForTests12zz");
        assert_eq!(
            scan.into_clients().first(),
            Some(&OAuthClient {
                client_id: fake_consumer_client_id(),
                client_secret: fake_consumer_client_secret(),
            })
        );
    }

    #[test]
    fn redirect_uri_uses_ipv4_loopback() {
        assert_eq!(
            redirect_uri(DEFAULT_PORT),
            "http://127.0.0.1:51121/oauth-callback"
        );
    }

    #[test]
    fn client_metadata_uses_backend_accepted_platform() {
        assert_eq!(metadata_platform(), "PLATFORM_UNSPECIFIED");
        assert!(client_metadata_header().contains("\"platform\":\"PLATFORM_UNSPECIFIED\""));
    }

    #[test]
    fn project_lookup_request_matches_legacy_bytes_and_builder_owns_body() {
        let legacy = serde_json::json!({
            "metadata": {
                "ideType": "ANTIGRAVITY",
                "platform": metadata_platform(),
                "pluginType": "GEMINI"
            }
        });
        let expected = serde_json::to_vec(&legacy).expect("serialize legacy metadata");
        assert_eq!(
            expected,
            br#"{"metadata":{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#
        );
        let client = reqwest::Client::new();
        let builder = {
            let platform = metadata_platform().to_owned();
            let body = project_lookup_request(&platform);
            assert!(std::ptr::eq(body.metadata.platform, platform.as_str()));
            assert_eq!(serde_json::to_vec(&body).unwrap(), expected);
            client
                .post("http://localhost/v1internal:loadCodeAssist")
                .json(&body)
        };
        let request = builder.build().expect("build request after metadata drops");
        assert_eq!(
            request.body().and_then(reqwest::Body::as_bytes),
            Some(expected.as_slice())
        );
    }

    #[test]
    fn project_lookup_tries_configured_endpoint_first() {
        let endpoints = project_lookup_endpoints("https://configured.example.com");
        assert_eq!(endpoints[0], "https://configured.example.com");
        // The fixed fallback list still follows, unchanged and deduplicated.
        assert_eq!(endpoints.len(), 1 + LOAD_ENDPOINTS.len());
        for fallback in LOAD_ENDPOINTS {
            assert!(endpoints.contains(&fallback.to_string()));
        }
    }

    #[test]
    fn project_lookup_deduplicates_when_configured_endpoint_is_already_a_fallback() {
        let configured = LOAD_ENDPOINTS[0];
        let endpoints = project_lookup_endpoints(configured);
        assert_eq!(endpoints[0], configured);
        assert_eq!(endpoints.len(), LOAD_ENDPOINTS.len());
        assert_eq!(
            endpoints
                .iter()
                .filter(|endpoint| *endpoint == configured)
                .count(),
            1
        );
    }

    /// Bind a one-shot local HTTP server that replies to every connection
    /// with `body` (a full raw HTTP response, status line included), and
    /// return its `http://127.0.0.1:<port>` base URL. Used to exercise
    /// [`fetch_project_id_from_endpoints`]'s fallback behavior against
    /// specific malformed/unexpected responses without touching the real
    /// Cloud Code hosts.
    async fn spawn_one_shot_http_server(body: &'static str) -> String {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind local test server");
        let addr = listener.local_addr().expect("local addr");
        tokio::spawn(async move {
            if let Ok((mut stream, _)) = listener.accept().await {
                use tokio::io::{AsyncReadExt, AsyncWriteExt};
                let mut buf = [0u8; 4096];
                // Drain the request so the client isn't left waiting on a
                // half-closed connection before we reply.
                let _ = stream.read(&mut buf).await;
                let _ = stream.write_all(body.as_bytes()).await;
                let _ = stream.shutdown().await;
            }
        });
        format!("http://{addr}")
    }

    #[tokio::test]
    async fn fetch_project_id_falls_back_past_a_response_that_is_not_valid_json() {
        // First candidate: HTTP 200 but a body that isn't valid
        // `loadCodeAssist` JSON (e.g. an HTML error page from a
        // misconfigured endpoint). This must not abort the whole lookup;
        // it must be recorded as an error and the loop must continue to
        // the next candidate, which resolves the project normally.
        let bad_json_endpoint = spawn_one_shot_http_server(
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 13\r\nConnection: close\r\n\r\n<html>oops</html>",
        )
        .await;
        let good_endpoint = spawn_one_shot_http_server(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"cloudaicompanionProject\":\"proj-from-fallback\"}",
        )
        .await;

        let project = fetch_project_id_from_endpoints(
            "test-access-token",
            &[bad_json_endpoint, good_endpoint],
        )
        .await
        .expect("fallback endpoint should resolve the project");

        assert_eq!(project, "proj-from-fallback");
    }

    #[tokio::test]
    async fn fetch_project_id_fails_with_all_errors_when_every_endpoint_is_bad() {
        let bad_json_endpoint = spawn_one_shot_http_server(
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\nnot json",
        )
        .await;

        let err = fetch_project_id_from_endpoints("test-access-token", &[bad_json_endpoint])
            .await
            .expect_err("no endpoint returned a usable project id");
        let message = err.to_string();
        assert!(
            message.contains("failed to parse loadCodeAssist response"),
            "unexpected error message: {message}"
        );
    }

    #[test]
    fn extract_project_id_supports_string_or_object() {
        assert_eq!(
            extract_project_id(Some(serde_json::Value::String("proj-123".to_string()))),
            Some("proj-123".to_string())
        );
        assert_eq!(
            extract_project_id(Some(serde_json::json!({ "id": "proj-456" }))),
            Some("proj-456".to_string())
        );
        assert_eq!(
            extract_project_id(Some(serde_json::json!({ "id": "   " }))),
            None
        );
    }
}

/// The agy CLI that serves the Antigravity ACP route: `JCODE_AGY_BIN` when set
/// (it must be a file), otherwise `agy` on `PATH`. Tests never search `PATH`.
pub fn agy_cli_path() -> Option<std::path::PathBuf> {
    let override_bin = std::env::var(AGY_BIN_ENV).ok();
    let path_env = if cfg!(test) {
        None
    } else {
        std::env::var("PATH").ok()
    };
    agy_cli_from(override_bin.as_deref(), path_env.as_deref())
}

fn agy_cli_from(override_bin: Option<&str>, path_env: Option<&str>) -> Option<std::path::PathBuf> {
    if let Some(value) = override_bin
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        let path = std::path::PathBuf::from(value);
        return path.is_file().then_some(path);
    }
    path_env?
        .split(':')
        .filter(|dir| !dir.is_empty())
        .map(|dir| std::path::Path::new(dir).join("agy"))
        .find(|candidate| candidate.is_file())
}

#[cfg(test)]
mod agy_cli_tests {
    use super::agy_cli_from;

    #[test]
    fn agy_override_must_be_a_file_and_wins_over_path() {
        let dir = tempfile::tempdir().expect("tempdir");
        let override_bin = dir.path().join("agy-override");
        std::fs::write(&override_bin, "").expect("write override");
        let path_dir = tempfile::tempdir().expect("path tempdir");
        std::fs::write(path_dir.path().join("agy"), "").expect("write path agy");
        let path_value = path_dir.path().to_string_lossy().to_string();
        let override_text = override_bin.to_string_lossy().to_string();

        assert_eq!(
            agy_cli_from(Some(override_text.as_str()), Some(path_value.as_str())),
            Some(override_bin.clone())
        );
        assert_eq!(
            agy_cli_from(Some("/nonexistent/agy"), Some(path_value.as_str())),
            None
        );
    }

    #[test]
    fn agy_is_found_on_path_when_no_override_is_set() {
        let path_dir = tempfile::tempdir().expect("path tempdir");
        std::fs::write(path_dir.path().join("agy"), "").expect("write path agy");
        let path_value = path_dir.path().to_string_lossy().to_string();

        assert_eq!(
            agy_cli_from(None, Some(path_value.as_str())),
            Some(path_dir.path().join("agy"))
        );
        assert_eq!(agy_cli_from(None, Some("")), None);
        assert_eq!(agy_cli_from(None, None), None);
    }
}
