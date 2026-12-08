//! Shared Jev typed Decisions transport, separate from chat completions.
//!
//! BYOK credentials are bound to fixed provider endpoints. The Jcode route uses
//! the configured trusted account gateway, and checks its live purpose-specific
//! capability before each evaluation. Credential presence is not entitlement.

use anyhow::{Context, Result, anyhow, bail, ensure};
use reqwest::{Client, Response, Url};
use serde_json::{Map, Value, json};
use std::time::Duration;

mod laya;
use laya::{configured_laya_base, laya_endpoint, resolve_laya_with, should_bypass_proxy};

const PROVIDER_ENV: &str = "JCODE_MEMORY_JEV_PROVIDER";
const LAYA_BASE_URL_ENV: &str = "JCODE_LAYA_BASE_URL";
const LAYA_DEFAULT_BASE: &str = "http://127.0.0.1:8080";
pub const DEFAULT_MEMORY_JEV_MODEL: &str = "typesafe/jev-1.13";
const MAX_REQUEST_BYTES: usize = 80 * 1024;
const MAX_RESPONSE_BYTES: usize = 256 * 1024;
const MAX_ME_BYTES: usize = 16 * 1024;
pub(crate) const MAX_QUESTIONS: usize = 24;
/// Typesafe direct accepts far more (256 verified live on 2026-09-23).
const TYPESAFE_MAX_QUESTIONS: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum JevPurpose {
    Memory,
}

impl JevPurpose {
    fn name(self) -> &'static str {
        match self {
            Self::Memory => "memory",
        }
    }

    fn capability(self) -> &'static str {
        match self {
            Self::Memory => "memory_jev",
        }
    }

    fn selector_with(
        self,
        env: impl FnOnce(&str) -> Result<String, std::env::VarError>,
        memory_default: impl FnOnce() -> String,
    ) -> Result<String> {
        let key = match self {
            Self::Memory => PROVIDER_ENV,
        };
        match env(key) {
            Ok(value) => Ok(value),
            Err(std::env::VarError::NotPresent) => Ok(match self {
                Self::Memory => memory_default(),
            }),
            Err(_) => bail!("{key} must contain a valid provider name"),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum JevProvider {
    OpenRouter,
    TypeSafe,
    Laya,
    Aimlapi,
    Jcode,
}

impl JevProvider {
    fn name(self) -> &'static str {
        match self {
            Self::OpenRouter => "openrouter",
            Self::TypeSafe => "typesafe",
            Self::Laya => "laya",
            Self::Aimlapi => "aimlapi",
            Self::Jcode => "jcode",
        }
    }

    fn credentials(self) -> (&'static str, &'static str) {
        match self {
            Self::OpenRouter => ("OPENROUTER_API_KEY", "openrouter.env"),
            Self::TypeSafe => ("TYPESAFE_API_KEY", "typesafe.env"),
            Self::Laya => ("LAYA_API_KEY", "laya.env"),
            Self::Aimlapi => ("AIMLAPI_API_KEY", "aimlapi.env"),
            Self::Jcode => (
                crate::subscription_catalog::JCODE_API_KEY_ENV,
                crate::subscription_catalog::JCODE_ENV_FILE,
            ),
        }
    }

    fn max_questions(self) -> usize {
        match self {
            Self::TypeSafe | Self::Laya => TYPESAFE_MAX_QUESTIONS,
            _ => MAX_QUESTIONS,
        }
    }

    fn model(self) -> &'static str {
        match self {
            Self::OpenRouter | Self::Jcode => DEFAULT_MEMORY_JEV_MODEL,
            Self::TypeSafe => "jev-latest",
            Self::Laya => "laya-latest",
            Self::Aimlapi => "typesafe/jev",
        }
    }

    fn endpoint(self, gateway_base: &str) -> Result<String> {
        Ok(match self {
            Self::OpenRouter => "https://openrouter.ai/api/alpha/decisions".into(),
            Self::TypeSafe => "https://api.typesafe.ai/v1/systemone".into(),
            Self::Laya => laya_endpoint(gateway_base)?,
            Self::Aimlapi => "https://api.aimlapi.com/v1/decisions".into(),
            Self::Jcode => format!("{}/decisions", trusted_gateway_base(gateway_base)?),
        })
    }
}

fn configured_model_override(purpose: JevPurpose) -> Option<String> {
    let (env, configured) = match purpose {
        JevPurpose::Memory => (
            "JCODE_MEMORY_JEV_MODEL",
            crate::config::config().agents.memory_jev_model.clone(),
        ),
    };
    resolve_model_override(std::env::var(env).ok(), configured)
}

fn resolve_model_override(
    environment: Option<String>,
    configured: Option<String>,
) -> Option<String> {
    environment
        .or(configured)
        .map(|model| model.trim().to_string())
        .filter(|model| !model.is_empty())
}

fn resolve_jev_model(purpose: JevPurpose, provider: JevProvider) -> String {
    configured_model_override(purpose).unwrap_or_else(|| provider.model().to_string())
}

/// Do not derive Debug: this contains a provider secret.
#[derive(Clone)]
pub struct JevClient {
    client: Client,
    purpose: JevPurpose,
    provider: JevProvider,
    model_id: String,
    api_key: String,
    endpoint: String,
    me_endpoint: Option<String>,
}

impl JevClient {
    /// A configured credential route exists. This is not a health or entitlement
    /// probe. In particular, Jcode entitlement is checked live by `evaluate`.
    pub fn available() -> bool {
        Self::resolve(JevPurpose::Memory).is_ok()
    }

    pub fn new() -> Result<Self> {
        Self::for_purpose(JevPurpose::Memory)
    }

    fn for_purpose(purpose: JevPurpose) -> Result<Self> {
        let (provider, api_key, endpoint, me_endpoint) = Self::resolve(purpose)?;
        let bypass_proxy = should_bypass_proxy(provider, &endpoint);
        let build = || {
            client_builder_for(bypass_proxy)
                .build()
                .map_err(|_| anyhow!("Could not initialize the Jev decision client"))
        };
        let client = build()?;
        Ok(Self {
            client,
            purpose,
            provider,
            model_id: resolve_jev_model(purpose, provider),
            api_key,
            endpoint,
            me_endpoint,
        })
    }

    fn resolve(purpose: JevPurpose) -> Result<(JevProvider, String, String, Option<String>)> {
        let selector = purpose.selector_with(
            |key| std::env::var(key),
            || crate::config::config().agents.memory_jev_provider.clone(),
        )?;
        // Unlike the API-key helper, this does not consult registered
        // cross-provider fallback resolvers or the shared compatible slot.
        let load = |env: &str, file: &str| {
            crate::provider_catalog::load_env_value_from_env_or_config(env, file)
        };
        let (provider, api_key) = resolve_with(&selector, load)?;
        let base = match provider {
            JevProvider::Jcode => crate::subscription_api::configured_api_base(),
            JevProvider::Laya => configured_laya_base(),
            _ => String::new(),
        };
        let endpoint = provider.endpoint(&base)?;
        let me_endpoint = if provider == JevProvider::Jcode {
            Some(format!("{}/me", trusted_gateway_base(&base)?))
        } else {
            None
        };
        Ok((provider, api_key, endpoint, me_endpoint))
    }

    pub fn provider_name(&self) -> &str {
        self.provider.name()
    }

    pub fn model_id(&self) -> &str {
        &self.model_id
    }

    /// Return the full typed Decisions response, including provider usage.
    /// Never retries using another provider or account after an auth/billing
    /// failure. Callers own the relevance threshold and uncertainty policy.
    pub async fn evaluate(&self, state: Value, questions: Map<String, Value>) -> Result<Value> {
        self.evaluate_policy(state, questions, true).await
    }

    /// A single bounded classification, with no hedging or transient retries.
    /// Retains the same provider binding, entitlement and typed-answer checks.
    pub async fn evaluate_once(
        &self,
        state: Value,
        questions: Map<String, Value>,
    ) -> Result<Value> {
        self.evaluate_policy(state, questions, false).await
    }

    async fn evaluate_policy(
        &self,
        state: Value,
        questions: Map<String, Value>,
        retry: bool,
    ) -> Result<Value> {
        let body = request_body_with_model(self.provider, &self.model_id, state, &questions)?;
        if let Some(endpoint) = &self.me_endpoint {
            let response = self
                .client
                .get(endpoint)
                .bearer_auth(&self.api_key)
                .timeout(crate::subscription_api::ME_FETCH_TIMEOUT)
                .send()
                .await
                .map_err(|_| {
                    anyhow!(
                        "Could not verify Jcode {} entitlement; try again later",
                        self.purpose.name()
                    )
                })?;
            let me = read_response(response, MAX_ME_BYTES, self.provider).await?;
            ensure!(
                me["capabilities"]
                    .get(self.purpose.capability())
                    .and_then(Value::as_bool)
                    == Some(true),
                "Jcode Jev {} is unavailable for this account or gateway. An active entitled subscription and a gateway with {} support are required. Configure a Jev BYOK provider to use your own account.",
                self.purpose.name(),
                self.purpose.capability()
            );
        }
        let value = if retry {
            self.send(&self.endpoint, body).await?
        } else {
            let response = self
                .send_once(&self.client, &self.endpoint, body.into())
                .await?;
            read_response(response, MAX_RESPONSE_BYTES, self.provider).await?
        };
        validate_answers(&value, &questions).with_context(|| {
            format!(
                "Jev model '{}' returned an incompatible Decisions response",
                self.model_id
            )
        })?;
        Ok(value)
    }

    async fn send(&self, endpoint: &str, body: Vec<u8>) -> Result<Value> {
        self.send_with(&self.client, endpoint, body.into()).await
    }

    /// Decisions requests are side-effect-free classifications, so transient
    /// overload responses (429/502/503/504/529) are retried with a short bounded
    /// backoff on the same provider and account. Auth, billing, redirect, and
    /// other failures are never retried and never fall back to another account.
    async fn send_with(
        &self,
        client: &Client,
        endpoint: &str,
        body: bytes::Bytes,
    ) -> Result<Value> {
        let mut attempt = 0;
        loop {
            let response = self.send_once(client, endpoint, body.clone()).await?;
            let status = response.status().as_u16();
            // A long Retry-After means a plan quota (hours), not overload.
            // Retrying cannot succeed, so surface the upgrade prompt at once.
            let long_wait = response
                .headers()
                .get(reqwest::header::RETRY_AFTER)
                .and_then(|value| value.to_str().ok())
                .and_then(|value| value.trim().parse::<u64>().ok())
                .is_some_and(|secs| Duration::from_secs(secs) > MAX_RETRY_AFTER);
            if attempt < TRANSIENT_RETRY_DELAYS.len() && is_transient_status(status) && !long_wait {
                let delay = retry_after(&response).unwrap_or(TRANSIENT_RETRY_DELAYS[attempt]);
                attempt += 1;
                crate::logging::info(&format!(
                    "Jev {} returned HTTP {status}; retry {attempt}/{} in {}ms",
                    self.provider.name(),
                    TRANSIENT_RETRY_DELAYS.len(),
                    delay.as_millis()
                ));
                tokio::time::sleep(delay).await;
                continue;
            }
            if status == 400 || status == 404 {
                bail!(
                    "Jev request for model '{}' returned HTTP {status}; verify the model supports the selected Decisions endpoint",
                    self.model_id
                );
            }
            return read_response(response, MAX_RESPONSE_BYTES, self.provider).await;
        }
    }

    async fn send_once(
        &self,
        client: &Client,
        endpoint: &str,
        body: bytes::Bytes,
    ) -> Result<Response> {
        let mut request = client
            .post(endpoint)
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .body(body);
        if !self.api_key.is_empty() {
            request = request.bearer_auth(&self.api_key);
        }
        if self.provider == JevProvider::OpenRouter {
            request = request.header("HTTP-Referer", "https://jcode.sh").header(
                "X-Title",
                match self.purpose {
                    JevPurpose::Memory => "Jcode Memory",
                },
            );
        }
        request.send().await.map_err(|_| {
            anyhow!("Jev decision request failed or timed out; check the selected provider")
        })
    }
}

#[cfg(not(test))]
const TRANSIENT_RETRY_DELAYS: [Duration; 2] =
    [Duration::from_millis(600), Duration::from_millis(1800)];
#[cfg(test)]
const TRANSIENT_RETRY_DELAYS: [Duration; 2] = [Duration::from_millis(1), Duration::from_millis(1)];
const MAX_RETRY_AFTER: Duration = Duration::from_secs(5);

fn is_transient_status(status: u16) -> bool {
    matches!(status, 429 | 502 | 503 | 504 | 529)
}

/// Honor a short numeric Retry-After. Long waits fail fast instead of
/// stalling the caller beyond the bounded retry budget.
fn retry_after(response: &Response) -> Option<Duration> {
    let secs: u64 = response
        .headers()
        .get(reqwest::header::RETRY_AFTER)?
        .to_str()
        .ok()?
        .trim()
        .parse()
        .ok()?;
    let delay = Duration::from_secs(secs);
    if cfg!(test) {
        return Some(Duration::from_millis(1));
    }
    (delay <= MAX_RETRY_AFTER).then_some(delay)
}

#[cfg(test)]
fn client_builder() -> reqwest::ClientBuilder {
    client_builder_for(false)
}

fn client_builder_for(bypass_proxy: bool) -> reqwest::ClientBuilder {
    let builder = Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(25))
        .redirect(reqwest::redirect::Policy::none());
    if bypass_proxy {
        builder.no_proxy()
    } else {
        builder
    }
}

#[path = "jev/route_resolution.rs"]
mod route_resolution;
use route_resolution::{resolve_with, trusted_gateway_base};
#[cfg(test)]
fn request_body(
    provider: JevProvider,
    state: Value,
    questions: &Map<String, Value>,
) -> Result<Vec<u8>> {
    request_body_with_model(provider, provider.model(), state, questions)
}

fn request_body_with_model(
    provider: JevProvider,
    model: &str,
    state: Value,
    questions: &Map<String, Value>,
) -> Result<Vec<u8>> {
    ensure!(
        state.is_string() || state.is_object() || state.is_array(),
        "Jev state must be text, an object, or an array"
    );
    ensure!(
        (1..=provider.max_questions()).contains(&questions.len()),
        "Jev requests require between 1 and {} questions",
        provider.max_questions()
    );
    for (id, question) in questions {
        ensure!(!id.is_empty() && id.len() <= 64, "Invalid Jev question ID");
        let instructions = &question["instructions"];
        ensure!(
            instructions.is_string() || instructions.is_object() || instructions.is_array(),
            "Jev questions require instructions"
        );
        match question["type"].as_str() {
            Some("noul") => {}
            Some("choice") => {
                let criteria = question["criteria"].as_object();
                ensure!(
                    criteria.is_some_and(|criteria| {
                        (2..=255).contains(&criteria.len())
                            && criteria.values().all(|v| v.is_string() || v.is_null())
                    }),
                    "Jev choice questions require 2 to 255 described options"
                );
            }
            Some("score") => ensure!(
                question["criteria"].as_array().is_some_and(|criteria| {
                    (2..=255).contains(&criteria.len()) && criteria.iter().all(Value::is_string)
                }),
                "Jev score questions require 2 to 255 level descriptions"
            ),
            _ => bail!("Unsupported Jev question type; expected noul, choice, or score"),
        }
        if provider == JevProvider::Jcode {
            ensure!(
                question["type"] == "noul"
                    && instructions.as_str().is_some_and(|s| !s.trim().is_empty())
                    && question["criteria"]["true"].is_string()
                    && question["criteria"]["false"].is_string(),
                "Jcode memory Decisions supports noul questions with text instructions and true/false criteria"
            );
        }
    }
    // String state is accepted by every provider and preserves the existing
    // OpenRouter Decisions wire contract. Direct providers retain structured data.
    let state =
        if matches!(provider, JevProvider::OpenRouter | JevProvider::Jcode) && !state.is_string() {
            Value::String(serde_json::to_string(&state).map_err(|_| anyhow!("Invalid Jev state"))?)
        } else {
            state
        };
    let body = serde_json::to_vec(&json!({
        "model": model, "state": state, "questions": questions
    }))
    .map_err(|_| anyhow!("Could not encode Jev request"))?;
    ensure!(
        body.len() <= MAX_REQUEST_BYTES,
        "Jev request exceeds the bounded context size"
    );
    Ok(body)
}

/// Parse the gateway's plan-quota body. Only trusted, bounded fields are kept,
/// and the upgrade link must be an https jcode.sh URL so a compromised or
/// misconfigured gateway cannot inject an arbitrary link into the UI.
async fn read_quota_exceeded(
    response: Response,
) -> Option<crate::subscription_notice::QuotaExceeded> {
    let bytes = response.bytes().await.ok()?;
    if bytes.len() > 4096 {
        return None;
    }
    let body: Value = serde_json::from_slice(&bytes).ok()?;
    let error = body.get("error")?;
    if error.get("code")?.as_str()? != "quota_exceeded" {
        return None;
    }
    let text = |key: &str| {
        error
            .get(key)
            .and_then(Value::as_str)
            .map(|value| value.chars().take(300).collect::<String>())
    };
    let upgrade_url = text("upgrade_url").filter(|url| {
        url.starts_with("https://jcode.sh/") || url.starts_with("https://www.jcode.sh/")
    });
    Some(crate::subscription_notice::QuotaExceeded {
        feature: text("purpose").unwrap_or_else(|| "decision".into()),
        tier: text("tier"),
        upgrade_tier: text("upgrade_tier"),
        upgrade_url,
        resets_at: text("resets_at"),
    })
}

async fn read_response(
    mut response: Response,
    limit: usize,
    provider: JevProvider,
) -> Result<Value> {
    let status = response.status();
    if !status.is_success() {
        if provider == JevProvider::Jcode && status.as_u16() == 429 {
            if let Some(quota) = read_quota_exceeded(response).await {
                crate::subscription_notice::record(quota.clone());
                return Err(quota.into());
            }
            bail!(
                "Jev returned HTTP 429: selected provider is rate limited or overloaded; try again later"
            );
        }
        let hint = match status.as_u16() {
            401 => "selected provider credential is invalid or revoked",
            403 => "selected provider denied access or the account is not entitled",
            402 => "selected provider credits or account spending limit are exhausted",
            404 => "selected gateway does not support this Jev endpoint",
            429 | 529 => "selected provider is rate limited or overloaded; try again later",
            300..=399 => "redirect refused to protect provider credentials",
            _ => "selected provider is unavailable or rejected the request",
        };
        bail!("Jev returned HTTP {}: {hint}", status.as_u16());
    }
    ensure!(
        !response
            .content_length()
            .is_some_and(|length| length > limit as u64),
        "Jev response exceeds the bounded response size"
    );
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| anyhow!("Could not read Jev response"))?
    {
        ensure!(
            bytes.len().saturating_add(chunk.len()) <= limit,
            "Jev response exceeds the bounded response size"
        );
        bytes.extend_from_slice(&chunk);
    }
    // Never retain serde's diagnostic, which can quote untrusted response data.
    serde_json::from_slice(&bytes).map_err(|_| anyhow!("Jev returned invalid response JSON"))
}

fn validate_answers(value: &Value, questions: &Map<String, Value>) -> Result<()> {
    let answers = value["answers"]
        .as_object()
        .ok_or_else(|| anyhow!("Jev returned no typed answers"))?;
    ensure!(
        answers.len() == questions.len(),
        "Jev returned an incomplete or unexpected answer set"
    );
    for (id, question) in questions {
        let answer = answers
            .get(id)
            .ok_or_else(|| anyhow!("Jev omitted a requested answer"))?;
        ensure!(
            answer["type"] == question["type"],
            "Jev answer type does not match its question"
        );
        if question["type"] == "noul" {
            ensure!(
                answer["noul"]
                    .as_f64()
                    .is_some_and(|v| v.is_finite() && (0.0..=1.0).contains(&v)),
                "Jev returned an invalid noul probability"
            );
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};

    pub(super) fn questions() -> Map<String, Value> {
        json!({"m0": {"type": "noul", "instructions": "Is this memory relevant?", "criteria": {"true": "Useful", "false": "Irrelevant"}}})
            .as_object().unwrap().clone()
    }

    pub(super) fn response() -> Value {
        json!({"answers": {"m0": {"type": "noul", "noul": 0.91}}, "usage": {"input_tokens": 123, "output_tokens": 4}})
    }

    #[test]
    fn memory_selector_reads_its_own_env_then_config_default() {
        let env = |key: &str| match key {
            PROVIDER_ENV => Ok("typesafe".into()),
            _ => panic!("unexpected configuration lookup"),
        };
        assert_eq!(
            JevPurpose::Memory.selector_with(env, || panic!()).unwrap(),
            "typesafe"
        );
        assert_eq!(
            JevPurpose::Memory
                .selector_with(
                    |key| {
                        assert_eq!(key, PROVIDER_ENV);
                        Err(std::env::VarError::NotPresent)
                    },
                    || "aimlapi".into(),
                )
                .unwrap(),
            "aimlapi"
        );
        assert!(
            JevPurpose::Memory
                .selector_with(
                    |_| Err(std::env::VarError::NotUnicode("invalid".into())),
                    || panic!("invalid override must not use defaults"),
                )
                .is_err()
        );
    }

    #[test]
    fn resolver_keeps_provider_credentials_and_endpoints_isolated() {
        for (selector, expected, key, file, endpoint, model) in [
            (
                "openrouter",
                JevProvider::OpenRouter,
                "OPENROUTER_API_KEY",
                "openrouter.env",
                "https://openrouter.ai/api/alpha/decisions",
                "typesafe/jev-1.13",
            ),
            (
                "typesafe",
                JevProvider::TypeSafe,
                "TYPESAFE_API_KEY",
                "typesafe.env",
                "https://api.typesafe.ai/v1/systemone",
                "jev-latest",
            ),
            (
                "laya",
                JevProvider::Laya,
                "LAYA_API_KEY",
                "laya.env",
                "http://127.0.0.1:8080/v1/systemone",
                "laya-latest",
            ),
            (
                "aimlapi",
                JevProvider::Aimlapi,
                "AIMLAPI_API_KEY",
                "aimlapi.env",
                "https://api.aimlapi.com/v1/decisions",
                "typesafe/jev",
            ),
            (
                "jcode",
                JevProvider::Jcode,
                "JCODE_API_KEY",
                "jcode-subscription.env",
                "https://api.jcode.sh/v1/decisions",
                "typesafe/jev-1.13",
            ),
        ] {
            let (provider, secret) = resolve_with(selector, |env, env_file| {
                assert_eq!((env, env_file), (key, file));
                Some(format!("test-{selector}"))
            })
            .unwrap();
            assert_eq!(provider, expected);
            assert_eq!(secret, format!("test-{selector}"));
            assert_eq!(
                provider
                    .endpoint(if provider == JevProvider::Laya {
                        ""
                    } else {
                        "https://api.jcode.sh/v1/"
                    })
                    .unwrap(),
                endpoint
            );
            assert_eq!(provider.model(), model);
        }
        // Laya works without an API key on loopback and normalizes custom base URLs.
        let (provider, secret) = resolve_with("laya", |_, _| None).unwrap();
        assert_eq!(provider, JevProvider::Laya);
        assert!(secret.is_empty());
        assert_eq!(
            JevProvider::Laya.endpoint("http://127.0.0.1:8000").unwrap(),
            "http://127.0.0.1:8000/v1/systemone"
        );
        assert_eq!(
            JevProvider::Laya
                .endpoint("http://localhost:8080/v1")
                .unwrap(),
            "http://localhost:8080/v1/systemone"
        );
        assert_eq!(
            JevProvider::Laya
                .endpoint("http://100.87.178.69:8000")
                .unwrap(),
            "http://100.87.178.69:8000/v1/systemone"
        );
        assert_eq!(
            JevProvider::Laya
                .endpoint("http://node.tailnet.ts.net:8000/v1/decisions")
                .unwrap(),
            "http://node.tailnet.ts.net:8000/v1/systemone"
        );
        for invalid in [
            "http://public.example.com:8080",
            "http://user:secret@127.0.0.1:8080",
            "http://127.0.0.1:8080?token=secret",
            "http://127.0.0.1:8080#frag",
        ] {
            assert!(JevProvider::Laya.endpoint(invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn explicit_missing_provider_never_uses_another_key() {
        let mut lookups = Vec::new();
        let error = resolve_with("typesafe", |env, _| {
            lookups.push(env.to_string());
            (env != "TYPESAFE_API_KEY").then(|| "other-provider-secret".into())
        })
        .err()
        .unwrap();
        assert_eq!(lookups, ["TYPESAFE_API_KEY"]);
        assert!(!error.to_string().contains("other-provider-secret"));
        assert!(
            error
                .to_string()
                .contains("TYPESAFE_API_KEY (typesafe.env)")
        );
        assert!(!error.to_string().contains("OPENROUTER_API_KEY"));
    }

    #[test]
    fn auto_prefers_included_subscription_without_shared_slot() {
        for available in [
            "OPENROUTER_API_KEY",
            "TYPESAFE_API_KEY",
            "AIMLAPI_API_KEY",
            "JCODE_API_KEY",
        ] {
            let (provider, _) = resolve_with("auto", |env, _| {
                assert!(!env.starts_with("JCODE_OPENROUTER"));
                (env == available).then(|| "test-secret".into())
            })
            .unwrap();
            assert_eq!(provider.credentials().0, available);
        }
        assert_eq!(
            resolve_with("auto", |_, _| Some("all-present".into()))
                .unwrap()
                .0,
            JevProvider::Jcode
        );
        // Typesafe direct wins over resellers of the same model.
        assert_eq!(
            resolve_with("auto", |env, _| (env != "JCODE_API_KEY")
                .then(|| "k".into()))
            .unwrap()
            .0,
            JevProvider::TypeSafe
        );
        // Deliberate BYOK remains available even when a Jcode login is present.
        assert_eq!(
            resolve_with("openrouter", |_, _| Some("all-present".into()))
                .unwrap()
                .0,
            JevProvider::OpenRouter
        );
        assert!(resolve_with("auto", |_, _| None).is_err());
        assert!(
            resolve_with("untrusted-selector", |_, _| panic!(
                "must not load any credential"
            ))
            .is_err()
        );
        assert!(
            resolve_with("", |_, _| panic!(
                "empty override must not choose another account"
            ))
            .is_err()
        );
    }

    #[test]
    fn empty_and_malformed_credentials_are_rejected_without_echoing() {
        assert!(resolve_with("openrouter", |_, _| Some(" \"\" ".into())).is_err());
        let secret = "sensitive\r\nheader";
        let error = resolve_with("openrouter", |_, _| Some(secret.into()))
            .err()
            .unwrap();
        assert!(!format!("{error:#}").contains("sensitive"));
    }

    #[test]
    fn gateway_requires_secure_trusted_base() {
        for base in [
            "https://api.jcode.sh/v1",
            "https://custom.example/v1/",
            "http://127.0.0.1:4444/v1",
            "http://[::1]:4444/v1",
            "http://localhost/v1",
        ] {
            assert!(trusted_gateway_base(base).is_ok(), "{base}");
        }
        for base in [
            "http://remote.example/v1",
            "https://user:secret@example.com/v1",
            "https://example.com/v1?key=secret",
            "https://example.com/v1#secret",
            "file:///secret",
            "not-a-url",
        ] {
            assert!(trusted_gateway_base(base).is_err());
        }
    }

    #[test]
    fn request_uses_decisions_not_chat_and_preserves_provider_models() {
        for provider in [
            JevProvider::OpenRouter,
            JevProvider::TypeSafe,
            JevProvider::Aimlapi,
            JevProvider::Jcode,
        ] {
            let body: Value = serde_json::from_slice(
                &request_body(provider, json!({"memory": "example"}), &questions()).unwrap(),
            )
            .unwrap();
            assert_eq!(body["model"], provider.model());
            assert_eq!(body["questions"], Value::Object(questions()));
            assert!(body.get("messages").is_none());
        }
    }

    #[test]
    fn request_bounds_and_gateway_contract_are_checked_before_network() {
        assert!(
            request_body(
                JevProvider::OpenRouter,
                json!("x".repeat(MAX_REQUEST_BYTES)),
                &questions()
            )
            .is_err()
        );
        assert!(request_body(JevProvider::OpenRouter, Value::Null, &questions()).is_err());
        assert!(request_body(JevProvider::OpenRouter, json!("state"), &Map::new()).is_err());
        let many = (0..25)
            .map(|i| (format!("m{i}"), questions()["m0"].clone()))
            .collect();
        assert!(request_body(JevProvider::Jcode, json!("state"), &many).is_err());
        let choice = json!({"pick": {"type": "choice", "instructions": "Pick", "criteria": {"a": "A", "b": "B"}}}).as_object().unwrap().clone();
        assert!(request_body(JevProvider::OpenRouter, json!("state"), &choice).is_ok());
        assert!(request_body(JevProvider::Jcode, json!("state"), &choice).is_err());
        let mut missing_criteria = questions();
        missing_criteria
            .get_mut("m0")
            .unwrap()
            .as_object_mut()
            .unwrap()
            .remove("criteria");
        assert!(request_body(JevProvider::Jcode, json!("state"), &missing_criteria).is_err());
    }

    #[test]
    fn answers_must_match_questions_and_have_valid_noul_probabilities() {
        assert!(validate_answers(&response(), &questions()).is_ok());
        for value in [
            json!({}),
            json!({"answers": {}}),
            json!({"answers": {"other": {"type": "noul", "noul": 0.9}}}),
            json!({"answers": {"m0": {"type": "choice", "noul": 0.9}}}),
            json!({"answers": {"m0": {"type": "noul", "noul": 1.1}}}),
        ] {
            assert!(validate_answers(&value, &questions()).is_err());
        }
    }

    // One listener can serve preflight + decision, and captures the exact wire
    // requests without touching credentials, process environment, or real APIs.
    pub(super) type MockReply = (u16, String, Vec<(String, String)>);

    pub(super) fn mock_server(
        replies: Vec<MockReply>,
    ) -> (String, std::thread::JoinHandle<Vec<String>>) {
        let count = replies.len();
        let mut replies = replies.into_iter();
        mock_server_with(count, move |_| replies.next().unwrap())
    }

    /// Serve `count` requests, choosing each reply from the request itself, so
    /// concurrent requests get correct replies whatever order they connect in.
    pub(super) fn mock_server_with(
        count: usize,
        mut respond: impl FnMut(&str) -> MockReply + Send + 'static,
    ) -> (String, std::thread::JoinHandle<Vec<String>>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let worker = std::thread::spawn(move || {
            let mut requests = Vec::new();
            for _ in 0..count {
                let deadline = std::time::Instant::now() + Duration::from_secs(30);
                let mut stream = loop {
                    match listener.accept() {
                        Ok((stream, _)) => break stream,
                        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                            assert!(
                                std::time::Instant::now() < deadline,
                                "expected mock request"
                            );
                            std::thread::sleep(Duration::from_millis(5));
                        }
                        Err(error) => panic!("accept: {error}"),
                    }
                };
                // On BSD/macOS an accepted socket inherits the listener's
                // non-blocking flag, so without this the timed read below
                // returns WouldBlock instead of waiting for the request.
                stream.set_nonblocking(false).unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(5)))
                    .unwrap();
                let mut bytes = Vec::new();
                let mut buffer = [0u8; 4096];
                loop {
                    let n = stream.read(&mut buffer).unwrap();
                    assert_ne!(n, 0);
                    bytes.extend_from_slice(&buffer[..n]);
                    if let Some(end) = bytes.windows(4).position(|part| part == b"\r\n\r\n") {
                        let headers = String::from_utf8_lossy(&bytes[..end]);
                        let len = headers
                            .lines()
                            .find_map(|line| {
                                let (key, value) = line.split_once(':')?;
                                key.eq_ignore_ascii_case("content-length")
                                    .then(|| value.trim().parse::<usize>().unwrap())
                            })
                            .unwrap_or(0);
                        if bytes.len() >= end + 4 + len {
                            break;
                        }
                    }
                }
                let request = String::from_utf8(bytes).unwrap();
                let (status, body, headers) = respond(&request);
                requests.push(request);
                let chunked = headers.iter().any(|(key, value)| {
                    key.eq_ignore_ascii_case("transfer-encoding") && value == "chunked"
                });
                let extra: String = headers
                    .into_iter()
                    .map(|(k, v)| format!("{k}: {v}\r\n"))
                    .collect();
                let (length_header, wire_body) = if chunked {
                    (
                        String::new(),
                        format!("{:x}\r\n{body}\r\n0\r\n\r\n", body.len()),
                    )
                } else {
                    (format!("Content-Length: {}\r\n", body.len()), body)
                };
                let reply = format!(
                    "HTTP/1.1 {status} Mock\r\nContent-Type: application/json\r\n{length_header}Connection: close\r\n{extra}\r\n{wire_body}"
                );
                // A bounded client may close early on an oversized response.
                let _ = stream.write_all(reply.as_bytes());
            }
            requests
        });
        (base, worker)
    }

    pub(super) fn mock_client(base: &str, provider: JevProvider) -> JevClient {
        JevClient {
            client: client_builder().no_proxy().build().unwrap(),
            purpose: JevPurpose::Memory,
            provider,
            model_id: provider.model().to_string(),
            api_key: "test-route-secret".into(),
            endpoint: format!("{base}/v1/decisions"),
            me_endpoint: (provider == JevProvider::Jcode).then(|| format!("{base}/v1/me")),
        }
    }

    #[tokio::test]
    async fn shared_retry_body_preserves_every_large_request_byte() {
        let (base, worker) = mock_server(vec![
            (503, "overloaded".into(), vec![]),
            (529, "overloaded".into(), vec![]),
            (200, response().to_string(), vec![]),
        ]);
        let client = mock_client(&base, JevProvider::OpenRouter);
        let original = request_body(
            JevProvider::OpenRouter,
            json!({"memory": "界\n🦀".repeat(8_000)}),
            &questions(),
        )
        .unwrap();
        assert!(original.len() > 64 * 1024);
        assert!(original.len() <= MAX_REQUEST_BYTES);
        let result = client
            .send(&client.endpoint, original.clone())
            .await
            .unwrap();
        assert!(validate_answers(&result, &questions()).is_ok());
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 3);
        for request in requests {
            let (headers, body) = request.split_once("\r\n\r\n").unwrap();
            assert_eq!(body.as_bytes(), original);
            assert!(
                headers
                    .to_ascii_lowercase()
                    .contains("authorization: bearer test-route-secret")
            );
            assert!(headers.contains("Jcode Memory"));
        }
    }

    #[test]
    fn model_override_precedence_and_provider_defaults() {
        assert_eq!(
            resolve_model_override(Some(" custom/model ".into()), Some("config/model".into())),
            Some("custom/model".into())
        );
        assert_eq!(
            resolve_model_override(None, Some(" config/model ".into())),
            Some("config/model".into())
        );
        assert_eq!(resolve_model_override(None, None), None);
        assert_eq!(
            resolve_model_override(Some(" ".into()), Some("config/model".into())),
            None
        );
        assert_eq!(JevProvider::OpenRouter.model(), "typesafe/jev-1.13");
        assert_eq!(JevProvider::Jcode.model(), "typesafe/jev-1.13");
        assert_eq!(JevProvider::TypeSafe.model(), "jev-latest");
        assert_eq!(JevProvider::Aimlapi.model(), "typesafe/jev");
    }

    #[test]
    fn request_body_uses_explicit_model_override() {
        let body = request_body_with_model(
            JevProvider::OpenRouter,
            "typesafe/jev-1.14",
            json!("query"),
            &questions(),
        )
        .unwrap();
        let body: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(body["model"], "typesafe/jev-1.14");
    }

    #[tokio::test]
    async fn client_reports_and_sends_the_same_configured_model() {
        let (base, worker) = mock_server(vec![(200, response().to_string(), vec![])]);
        let mut client = mock_client(&base, JevProvider::OpenRouter);
        client.model_id = "typesafe/jev-1.14".into();
        assert_eq!(client.model_id(), "typesafe/jev-1.14");
        client.evaluate(json!("query"), questions()).await.unwrap();
        let requests = worker.join().unwrap();
        let body: Value =
            serde_json::from_str(requests[0].split_once("\r\n\r\n").unwrap().1).unwrap();
        assert_eq!(body["model"], client.model_id());
    }

    #[tokio::test]
    async fn rejected_model_returns_bounded_error_without_fallback() {
        let (base, worker) = mock_server(vec![(400, "unsupported model".into(), vec![])]);
        let mut client = mock_client(&base, JevProvider::OpenRouter);
        client.model_id = "typesafe/jev-1.14".into();
        let error = client
            .evaluate(json!("query"), questions())
            .await
            .unwrap_err()
            .to_string();
        assert!(error.contains("typesafe/jev-1.14"));
        assert!(error.contains("HTTP 400"));
        assert!(error.contains("Decisions endpoint"));
        assert_eq!(worker.join().unwrap().len(), 1);
    }

}

#[cfg(test)]
mod transport_tests;
