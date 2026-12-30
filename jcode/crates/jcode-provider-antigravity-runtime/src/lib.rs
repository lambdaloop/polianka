//! Antigravity provider runtime (Google Cloud Code backend multiplexing
//! Gemini/Claude/gpt-oss upstreams), moved out of `jcode-base` so provider
//! edits compile only this crate plus a binary relink instead of rebuilding
//! the base -> app-core -> tui spine. The binary's composition root registers
//! [`AntigravityProvider`] with `jcode_base::provider::external` at startup.

use anyhow::{Context, Result};
use async_trait::async_trait;
use jcode_base::auth::antigravity as antigravity_auth;
use jcode_message_types::{ConnectionPhase, Message, StreamEvent, ToolDefinition};
use jcode_provider_antigravity::{
    AICODE_ACCOUNT_TRACK_CONSUMER, AICODE_ACCOUNT_TRACK_HEADER, AVAILABLE_MODELS, CatalogModel,
    CatalogSnapshot, DEFAULT_FALLBACK_MODEL, PersistedCatalog, X_GOOG_API_CLIENT,
    antigravity_cli_user_agent, antigravity_compatible_schema, antigravity_user_agent,
    catalog_is_stale, catalog_model_detail, client_metadata_header, is_retryable_empty_turn,
    merge_antigravity_model_ids, model_is_claude, model_is_gemini, remap_unsupported_model,
    requires_consumer_identity, stream_generate_content_api_url,
};
#[cfg(test)]
use jcode_provider_antigravity::{
    flatten_schema_combiners, metadata_platform, strip_numeric_schema_bounds,
};
use jcode_provider_core::{EventStream, Provider};
use jcode_provider_gemini::{
    CodeAssistGenerateRequest, CodeAssistGenerateResponse, GeminiCandidate,
    GeminiFunctionCallingConfig, GeminiGenerationConfig, GeminiPart, GeminiPromptFeedback,
    GeminiThinkingConfig, GeminiToolConfig, GeminiUsageMetadata, VertexGenerateContentRequest,
    VertexGenerateContentResponse,
};
use serde_json::{Value, json};
use std::sync::{Arc, RwLock};
use tokio::sync::mpsc;
use tokio_stream::wrappers::ReceiverStream;
use uuid::Uuid;

mod transport;

const DEFAULT_MODEL: &str = "default";

/// Opt-in for the legacy `agy` ACP transport. It is off by default: `agy` is
/// spawned fresh for every turn and opens a new conversation each time, so the
/// backend never sees a stable prompt prefix and never reports cached input.
/// The native HTTPS route is the only one that lets jcode's conversation prefix
/// be reused, so turns always take it unless someone asks for the ACP transport
/// explicitly.
const AGY_ACP_ENV: &str = "JCODE_ANTIGRAVITY_AGY_ACP";

fn agy_acp_opt_in() -> bool {
    std::env::var(AGY_ACP_ENV)
        .map(|value| {
            !matches!(
                value.trim().to_ascii_lowercase().as_str(),
                "" | "0" | "false" | "off" | "no"
            )
        })
        .unwrap_or(false)
}

pub struct AntigravityProvider {
    client: reqwest::Client,
    model: Arc<RwLock<String>>,
    fetched_catalog: Arc<RwLock<Vec<CatalogModel>>>,
    /// Backend-advertised default agent model id (from `fetchAvailableModels`).
    /// Used to resolve the `"default"` alias to a real model for inference.
    backend_default_model: Arc<RwLock<Option<String>>>,
    /// `agy` binary for the opt-in ACP transport. Always `None` unless
    /// `JCODE_ANTIGRAVITY_AGY_ACP` asks for it.
    agy_binary: Option<std::path::PathBuf>,
}

impl Clone for AntigravityProvider {
    fn clone(&self) -> Self {
        Self {
            client: self.client.clone(),
            model: self.model.clone(),
            fetched_catalog: self.fetched_catalog.clone(),
            backend_default_model: self.backend_default_model.clone(),
            agy_binary: self.agy_binary.clone(),
        }
    }
}

impl AntigravityProvider {
    fn load_persisted_catalog() -> Option<PersistedCatalog> {
        jcode_base::provider::antigravity::load_persisted_catalog()
    }

    fn persist_catalog(snapshot: &CatalogSnapshot) {
        jcode_base::provider::antigravity::persist_catalog(snapshot);
    }

    fn seed_cached_catalog(&self) {
        if let Some(catalog) = Self::load_persisted_catalog() {
            if catalog_is_stale(&catalog.fetched_at_rfc3339) {
                jcode_base::logging::info(
                    "Loaded stale persisted Antigravity model catalog; a refresh will update it on next prefetch",
                );
            }
            if let Some(default_model_id) = catalog.default_model_id.clone() {
                *self
                    .backend_default_model
                    .write()
                    .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(default_model_id);
            }
            if let Ok(mut models) = self.fetched_catalog.write() {
                *models = catalog.models;
            }
        }
    }

    /// Whether turns and catalog fetches go over the native HTTPS Cloud Code
    /// route rather than the opt-in `agy` ACP transport.
    ///
    /// This is the decision users care about: the native route is the one that
    /// authenticates with jcode's own Antigravity tokens, so a `gemini-4-neon-*`
    /// turn is always served by that auth unless the ACP transport was asked for
    /// via `JCODE_ANTIGRAVITY_AGY_ACP`.
    fn uses_native_route(&self) -> bool {
        self.agy_binary.is_none()
    }

    /// The `agy` binary to drive, honoring the opt-in. Returning `None` keeps the
    /// native route even when `agy` is installed and on `PATH`.
    fn configured_agy_binary() -> Option<std::path::PathBuf> {
        if !agy_acp_opt_in() {
            return None;
        }
        transport::agy_binary()
    }

    pub fn new() -> Self {
        let model =
            std::env::var("JCODE_ANTIGRAVITY_MODEL").unwrap_or_else(|_| DEFAULT_MODEL.into());

        let provider = Self {
            client: jcode_provider_core::shared_http_client(),
            model: Arc::new(RwLock::new(model)),
            fetched_catalog: Arc::new(RwLock::new(Vec::new())),
            backend_default_model: Arc::new(RwLock::new(None)),
            agy_binary: Self::configured_agy_binary(),
        };
        provider.seed_cached_catalog();
        provider
    }

    fn fetched_catalog(&self) -> Vec<CatalogModel> {
        self.fetched_catalog
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }

    fn backend_default_model(&self) -> Option<String> {
        self.backend_default_model
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }

    /// Resolve the live OAuth credential the runtime would use, for the
    /// provider-doctor's native Antigravity driver.
    ///
    /// Antigravity authenticates exclusively via the Google OAuth tokens minted
    /// by `jcode login --provider antigravity`; there is no API-key path. This
    /// loads (and refreshes if needed) those tokens through the exact same code
    /// path inference uses, returning only the resolved Google account email so
    /// the doctor can confirm the credential without ever surfacing the token
    /// itself.
    pub async fn resolve_account_for_doctor(&self) -> Result<String> {
        let tokens = antigravity_auth::load_or_refresh_tokens().await?;
        if tokens.access_token.trim().is_empty() {
            anyhow::bail!("resolved an empty Antigravity access token");
        }
        match antigravity_auth::fetch_email(&tokens.access_token).await {
            Ok(email) if !email.trim().is_empty() => Ok(email),
            _ => Ok(String::new()),
        }
    }

    /// Fetch the live Antigravity model catalog using the resolved credential.
    ///
    /// Mirrors [`Provider::prefetch_models`] but returns the available model ids
    /// to the caller (rather than only persisting them) so the doctor can assert
    /// the live `fetchAvailableModels` endpoint works and that the model under
    /// test is in the live catalog. The warm catalog is persisted exactly like
    /// the runtime's own prefetch so the rest of the process benefits.
    pub async fn fetch_live_model_ids_for_doctor(&self) -> Result<Vec<String>> {
        let snapshot = self.fetch_available_models().await?;
        if snapshot.models.is_empty() {
            anyhow::bail!("Antigravity model catalog returned no models");
        }
        Self::persist_catalog(&snapshot);
        if let Some(default_model_id) = snapshot.default_model_id.clone() {
            *self
                .backend_default_model
                .write()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(default_model_id);
        }
        let model_ids: Vec<String> = snapshot
            .models
            .iter()
            .filter(|model| model.available)
            .map(|model| model.id.clone())
            .collect();
        *self
            .fetched_catalog
            .write()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = snapshot.models;
        if model_ids.is_empty() {
            anyhow::bail!("Antigravity model catalog returned no available models");
        }
        Ok(model_ids)
    }

    /// Live catalog snapshot for the `/usage` report: per-model quota
    /// (`remaining_fraction_milli`) and reset times. Persists the warm catalog
    /// like the runtime prefetch so the rest of the process benefits.
    pub async fn fetch_catalog_snapshot_for_usage(&self) -> Result<CatalogSnapshot> {
        let snapshot =
            jcode_base::provider::antigravity::fetch_catalog_snapshot(&self.client).await?;
        if snapshot.models.is_empty() {
            anyhow::bail!("Antigravity model catalog returned no models");
        }
        Self::persist_catalog(&snapshot);
        Ok(snapshot)
    }

    /// Resolve a requested model id into a real backend model id. The literal
    /// alias `"default"` (and the empty string) is rejected by the
    /// `generateContent` endpoint with HTTP 404, so it is mapped to the
    /// backend-advertised default, then to a known-good catalog model, and
    /// finally to a hardcoded fallback.
    ///
    /// Note: this only resolves the `"default"` alias / empty input. An
    /// explicit model id from the user is honoured verbatim, except for ids
    /// the backend advertises but cannot actually service, which are remapped
    /// to an equivalent working id via [`remap_unsupported_model`].
    fn resolve_model_for_request(&self, model: &str) -> String {
        let trimmed = model.trim();
        if !trimmed.is_empty() && trimmed != DEFAULT_MODEL {
            return remap_unsupported_model(trimmed).to_string();
        }

        if let Some(backend_default) = self
            .backend_default_model()
            .map(|id| id.trim().to_string())
            .filter(|id| !id.is_empty() && id != DEFAULT_MODEL)
        {
            return backend_default;
        }

        // No backend-advertised default: pick a usable catalog model. Prefer a
        // Gemini model, which works reliably with tool use on this backend.
        // Claude models on the Cloud Code backend currently reject jcode's tool
        // schemas (they require JSON Schema draft 2020-12), so they are a poor
        // automatic default even when listed first in the catalog.
        let catalog = self.fetched_catalog();
        if let Some(gemini_model) = catalog
            .iter()
            .find(|model| {
                model.available
                    && model.id.trim() != DEFAULT_MODEL
                    && model.id.starts_with("gemini-")
            })
            .map(|model| model.id.clone())
        {
            return gemini_model;
        }
        if let Some(catalog_model) = catalog
            .iter()
            .find(|model| model.available && model.id.trim() != DEFAULT_MODEL)
            .map(|model| model.id.clone())
        {
            return catalog_model;
        }

        DEFAULT_FALLBACK_MODEL.to_string()
    }

    async fn fetch_available_models(&self) -> Result<CatalogSnapshot> {
        match &self.agy_binary {
            Some(binary) => transport::fetch_catalog(binary).await,
            None => jcode_base::provider::antigravity::fetch_catalog_snapshot(&self.client).await,
        }
    }

    /// Recover from a tool-schema rejection by learning what the backend
    /// refused and re-sending the turn without it.
    ///
    /// Because jcode advertises every tool on every request, one construct the
    /// backend dislikes 400s the whole session rather than one tool, and the
    /// historical fix has been to ship a new deny-list entry (#754, #687, #543,
    /// #446). `jcode-schema-dialect` instead parses the construct out of the
    /// error, persists it, and normalization strips it from then on, so the
    /// user's next turn works instead of their next upgrade.
    ///
    /// Returns `None` when the error is not a recoverable schema rejection, so
    /// the caller falls through to its other error handling. The quirk store
    /// only reports a construct as newly-learned once, which is what bounds
    /// this to a single retry per distinct construct.
    #[expect(
        clippy::too_many_arguments,
        reason = "mirrors generate_content's explicit per-request settings so the retry re-sends an identical turn"
    )]
    async fn retry_after_schema_rejection(
        &self,
        error: &str,
        model: &str,
        messages: &[Message],
        tools: &[ToolDefinition],
        system: &str,
        resume_session_id: Option<&str>,
        signature_policy: jcode_provider_gemini::SignaturePolicy,
        stream: &mut NativeStream<'_>,
    ) -> Option<Result<CodeAssistGenerateResponse>> {
        let resolved = self.resolve_model_for_request(model);
        let dialect = jcode_provider_antigravity::antigravity_dialect(&resolved);
        match jcode_schema_dialect::recover_from_error(error, dialect) {
            jcode_schema_dialect::RecoveryAction::NotSchemaRelated => None,
            jcode_schema_dialect::RecoveryAction::Unrecoverable { hint } => {
                jcode_base::logging::warn(&format!("Antigravity tool-schema rejection: {hint}"));
                None
            }
            jcode_schema_dialect::RecoveryAction::RetryWithoutConstruct { description } => {
                jcode_base::logging::warn(&format!("Antigravity {description}"));
                Some(
                    self.stream_generate_content(
                        stream,
                        model,
                        messages,
                        tools,
                        system,
                        resume_session_id,
                        false,
                        signature_policy,
                    )
                    .await,
                )
            }
        }
    }

    /// Resolve the account, project, model and payload for one native-route
    /// generateContent call.
    #[expect(
        clippy::too_many_arguments,
        reason = "the Code Assist call threads explicit per-request settings, including the signature policy, without hidden state"
    )]
    async fn prepare_generate_request(
        &self,
        model: &str,
        messages: &[Message],
        tools: &[ToolDefinition],
        system: &str,
        resume_session_id: Option<&str>,
        force_function_call: bool,
        signature_policy: jcode_provider_gemini::SignaturePolicy,
    ) -> Result<PreparedGenerate> {
        let mut tokens = antigravity_auth::load_or_refresh_tokens().await?;
        let consumer = tokens.is_consumer();
        let project = match tokens.resolved_project_id() {
            Some(project_id) => project_id,
            None => {
                let project_id = antigravity_auth::fetch_project_id(&tokens.access_token).await?;
                tokens.project_id = Some(project_id.clone());
                if let Err(error) = antigravity_auth::save_tokens(&tokens) {
                    jcode_base::logging::warn(&format!(
                        "Cannot persist discovered Antigravity project: {error}"
                    ));
                }
                project_id
            }
        };
        let resolved_model = self.resolve_model_for_request(model);
        let tools_is_empty = tools.is_empty();
        let mut tools = jcode_provider_gemini::build_tools(tools);
        // Normalize each tool's JSON schema for the specific Antigravity backend
        // path the resolved model uses. The Cloud Code backend forwards each
        // model family to a different upstream (Gemini-native, Gemini->Anthropic,
        // or an OpenAI-compatible bridge), and each upstream rejects a different
        // construct. Gemini-native accepts everything jcode emits, so Gemini
        // models pass through unchanged. See `antigravity_compatible_schema`.
        if let Some(tools) = tools.as_mut() {
            for tool in tools.iter_mut() {
                for decl in tool.function_declarations.iter_mut() {
                    decl.parameters =
                        antigravity_compatible_schema(&decl.parameters, &resolved_model);
                }
            }
        }
        let request = CodeAssistGenerateRequest {
            model: resolved_model,
            project,
            user_prompt_id: Uuid::new_v4().to_string(),
            request: VertexGenerateContentRequest {
                contents: jcode_provider_gemini::build_contents_with_signature_policy(
                    messages,
                    signature_policy,
                ),
                system_instruction: jcode_provider_gemini::build_system_instruction_with_tool_guard(
                    system,
                    !tools_is_empty,
                ),
                tools,
                tool_config: if tools_is_empty {
                    None
                } else {
                    // On a transparent retry after a MALFORMED_FUNCTION_CALL, force
                    // function-calling mode `ANY` so the model must emit a real
                    // functionCall instead of the Python-style pseudo-code that
                    // triggered the malformed turn (the proven recovery for this
                    // failure mode). Normal turns use `AUTO`.
                    Some(GeminiToolConfig {
                        function_calling_config: GeminiFunctionCallingConfig {
                            mode: if force_function_call { "ANY" } else { "AUTO" },
                        },
                    })
                },
                session_id: resume_session_id
                    .filter(|value| !value.trim().is_empty())
                    .map(str::to_string),
                // Ask for the reasoning parts. Without this the model thinks
                // silently, so a turn that reasons for seconds streams nothing at
                // all until the answer text is ready; with it, thinking arrives as
                // ThinkingDelta from the first produced token and the turn visibly
                // makes progress. The reasoning level is left unset because the
                // model id already encodes it (`-low`/`-medium`/`-high`/`-xhigh`).
                generation_config: Some(GeminiGenerationConfig {
                    thinking_config: Some(GeminiThinkingConfig {
                        include_thoughts: Some(true),
                        thinking_level: None,
                    }),
                }),
            },
        };

        log_canonical_input(model, &request);

        Ok(PreparedGenerate {
            request,
            access_token: tokens.access_token.clone(),
            consumer,
        })
    }

    /// Build the POST for one prepared generateContent request, unary or
    /// streaming. Cloud Code decides what an account may call from the request
    /// identity, not just the bearer token: consumer credentials need the
    /// Antigravity CLI User-Agent plus the account-track header, which is what
    /// the shipped `agy` client sends.
    fn generate_request_builder(
        &self,
        prepared: &PreparedGenerate,
        url: String,
    ) -> reqwest::RequestBuilder {
        let mut builder = self
            .client
            .post(url)
            .bearer_auth(&prepared.access_token)
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .header(
                reqwest::header::USER_AGENT,
                if prepared.consumer {
                    antigravity_cli_user_agent()
                } else {
                    antigravity_user_agent()
                },
            )
            .header("x-goog-api-client", X_GOOG_API_CLIENT)
            .header(
                "x-goog-request-params",
                format!("project={}", prepared.request.project),
            )
            .header("x-goog-client-metadata", client_metadata_header());
        if prepared.consumer {
            builder = builder.header(AICODE_ACCOUNT_TRACK_HEADER, AICODE_ACCOUNT_TRACK_CONSUMER);
        }
        builder
    }

    /// Send one native-route `streamGenerateContent` request and emit its chunks
    /// as they arrive.
    ///
    /// The unary `generateContent` RPC makes jcode wait for the complete answer
    /// before it can show a single token, which reads as a multi-second stall at
    /// the start of every turn. The SSE variant streams the same
    /// `CodeAssistGenerateResponse` envelope one `data:` line per chunk, so text
    /// and tool calls reach the agent loop while the model is still generating.
    /// Returns the response reassembled from every chunk so the caller's
    /// validation (empty or malformed turn, pseudo tool call, finish reason)
    /// sees the same shape the unary route produced.
    #[expect(
        clippy::too_many_arguments,
        reason = "mirrors prepare_generate_request's explicit per-request settings"
    )]
    async fn stream_generate_content(
        &self,
        stream: &mut NativeStream<'_>,
        model: &str,
        messages: &[Message],
        tools: &[ToolDefinition],
        system: &str,
        resume_session_id: Option<&str>,
        force_function_call: bool,
        signature_policy: jcode_provider_gemini::SignaturePolicy,
    ) -> Result<CodeAssistGenerateResponse> {
        let prepared = self
            .prepare_generate_request(
                model,
                messages,
                tools,
                system,
                resume_session_id,
                force_function_call,
                signature_policy,
            )
            .await?;
        let response = self
            .generate_request_builder(&prepared, stream_generate_content_api_url())
            .json(&prepared.request)
            .send()
            .await
            .context("Failed to send Antigravity streamGenerateContent request")?;
        let mut response =
            ensure_generate_success(response, prepared.consumer, &prepared.request.model).await?;

        // Cloud Code streams one `data:` line per chunk. Transport chunks do not
        // align with SSE lines (and can split a multi-byte character), so buffer
        // bytes and only decode complete lines.
        let mut assembled = AssembledResponse::default();
        let mut buffer: Vec<u8> = Vec::new();
        while let Some(bytes) = response
            .chunk()
            .await
            .context("Failed to read Antigravity streamGenerateContent chunk")?
        {
            buffer.extend_from_slice(&bytes);
            let mut consumed = 0usize;
            while let Some(offset) = buffer[consumed..].iter().position(|byte| *byte == b'\n') {
                let end = consumed + offset;
                let line = String::from_utf8_lossy(&buffer[consumed..end])
                    .trim()
                    .to_string();
                consumed = end + 1;
                let Some(payload) = line.strip_prefix("data:") else {
                    continue;
                };
                let payload = payload.trim();
                if payload.is_empty() || payload == "[DONE]" {
                    continue;
                }
                let chunk: CodeAssistGenerateResponse = serde_json::from_str(payload)
                    .with_context(|| {
                        format!(
                            "Failed to decode Antigravity stream chunk: {}",
                            jcode_base::util::truncate_str(payload, 200)
                        )
                    })?;
                assembled.ingest(&chunk);
                stream.emit_chunk(&chunk).await;
            }
            buffer.drain(..consumed);
        }
        stream.flush().await;
        Ok(assembled.into_response())
    }

    /// One native-route attempt, including the retries that need a fresh request
    /// (a rejected tool-schema construct and unsigned-history downgrade). Those
    /// fail before any event is emitted, so they are retried transparently here.
    #[expect(
        clippy::too_many_arguments,
        reason = "mirrors prepare_generate_request's explicit per-request settings"
    )]
    async fn attempt_generate_content(
        &self,
        tx: &mpsc::Sender<Result<StreamEvent>>,
        model: &str,
        messages: &[Message],
        tools: &[ToolDefinition],
        system: &str,
        resume_session_id: Option<&str>,
        force_function_call: bool,
        signature_policy: &mut jcode_provider_gemini::SignaturePolicy,
    ) -> Result<StreamedAttempt> {
        let mut stream = NativeStream::new(tx);
        match self
            .stream_generate_content(
                &mut stream,
                model,
                messages,
                tools,
                system,
                resume_session_id,
                force_function_call,
                *signature_policy,
            )
            .await
        {
            Ok(response) => Ok(StreamedAttempt {
                response,
                produced_output: stream.produced_output,
            }),
            Err(err) => {
                // Output was already streamed to the consumer, so resending the
                // turn would duplicate it. Surface the error instead.
                if stream.produced_output {
                    return Err(err);
                }
                let error = err.to_string();
                // A tool schema the backend rejects 400s every single turn, so
                // the provider is unusable until jcode ships a new deny-list
                // entry. Instead, learn the rejected construct from the error,
                // persist it, and retry the same turn without it. See
                // `jcode-schema-dialect`.
                if let Some(retried) = self
                    .retry_after_schema_rejection(
                        &error,
                        model,
                        messages,
                        tools,
                        system,
                        resume_session_id,
                        *signature_policy,
                        &mut stream,
                    )
                    .await
                {
                    return match retried {
                        Ok(response) => Ok(StreamedAttempt {
                            response,
                            produced_output: stream.produced_output,
                        }),
                        Err(retry_err) => Err(retry_err),
                    };
                }
                if !jcode_provider_gemini::is_missing_thought_signature_error(&error) {
                    return Err(err);
                }
                jcode_base::logging::warn(
                    "Antigravity rejected unsigned function calls; retrying with tool calls downgraded to text",
                );
                *signature_policy =
                    jcode_provider_gemini::SignaturePolicy::DowngradeToolCallsToText;
                let response = self
                    .stream_generate_content(
                        &mut stream,
                        model,
                        messages,
                        tools,
                        system,
                        resume_session_id,
                        force_function_call,
                        *signature_policy,
                    )
                    .await?;
                Ok(StreamedAttempt {
                    response,
                    produced_output: stream.produced_output,
                })
            }
        }
    }
}

/// Account, payload and credentials for one native-route generateContent call.
struct PreparedGenerate {
    request: CodeAssistGenerateRequest,
    access_token: String,
    consumer: bool,
}

/// Outcome of one streamed native-route attempt.
struct StreamedAttempt {
    /// Response reassembled from every streamed chunk.
    response: CodeAssistGenerateResponse,
    /// Whether this attempt already emitted text or a tool call to the
    /// consumer, which decides if a retry must roll the consumer back first.
    produced_output: bool,
}

/// Reject a non-2xx generateContent response with the actionable identity hint.
async fn ensure_generate_success(
    response: reqwest::Response,
    consumer: bool,
    model: &str,
) -> Result<reqwest::Response> {
    if response.status().is_success() {
        return Ok(response);
    }
    let status = response.status();
    let body = jcode_base::util::http_error_body(response, "HTTP error").await;
    let hint = if consumer {
        "\nThese are Antigravity CLI (consumer) credentials. If the account's subscription changed, run `jcode login --provider antigravity` to refresh them."
    } else if requires_consumer_identity(model) {
        "\nThis model is only served to Antigravity CLI (consumer) credentials. Run `jcode login --provider antigravity` to sign in with the consumer identity and retry."
    } else {
        ""
    };
    anyhow::bail!(
        "Antigravity generateContent failed (HTTP {}): {}{}",
        status,
        body.trim(),
        hint
    );
}

/// Incremental emitter for one native Antigravity attempt.
///
/// Holds the state a streamed turn needs across chunks: the pending
/// thought signature, whether anything replay-visible was already sent (so a
/// retry can roll the consumer back), and the last usage snapshot so unchanged
/// repeats are not re-emitted.
struct NativeStream<'a> {
    tx: &'a mpsc::Sender<Result<StreamEvent>>,
    pending_signature: Option<String>,
    produced_output: bool,
    last_usage: Option<(Option<u64>, Option<u64>, Option<u64>)>,
    last_model: Option<String>,
    streaming_phase_sent: bool,
}

impl<'a> NativeStream<'a> {
    fn new(tx: &'a mpsc::Sender<Result<StreamEvent>>) -> Self {
        Self {
            tx,
            pending_signature: None,
            produced_output: false,
            last_usage: None,
            last_model: None,
            streaming_phase_sent: false,
        }
    }

    /// Emit one streamed chunk: the connection phase on the first chunk, the
    /// resolved model, the usage snapshot, and every part of the first
    /// candidate.
    async fn emit_chunk(&mut self, chunk: &CodeAssistGenerateResponse) {
        if !self.streaming_phase_sent {
            self.streaming_phase_sent = true;
            let _ = self
                .tx
                .send(Ok(StreamEvent::ConnectionPhase {
                    phase: ConnectionPhase::Streaming,
                }))
                .await;
        }
        if let Some(model) = chunk
            .response
            .as_ref()
            .and_then(|response| response.model_version.as_ref())
            .filter(|model| !model.trim().is_empty())
            && self.last_model.as_deref() != Some(model.as_str())
        {
            self.last_model = Some(model.clone());
            let _ = self
                .tx
                .send(Ok(StreamEvent::ResolvedModel {
                    model: model.clone(),
                }))
                .await;
        }
        if let Some(usage) = chunk
            .response
            .as_ref()
            .and_then(|response| response.usage_metadata.as_ref())
        {
            // Streamed usage is cumulative, so each snapshot supersedes the
            // previous one. Skip repeats to keep the event stream quiet.
            let snapshot = (
                usage.input_token_count(),
                usage.output_token_count(),
                usage.cached_content_token_count,
            );
            if self.last_usage != Some(snapshot) {
                self.last_usage = Some(snapshot);
                let _ = self
                    .tx
                    .send(Ok(StreamEvent::TokenUsage {
                        input_tokens: snapshot.0,
                        output_tokens: snapshot.1,
                        cache_read_input_tokens: snapshot.2,
                        cache_creation_input_tokens: None,
                    }))
                    .await;
            }
        }
        let Some(content) = chunk
            .response
            .as_ref()
            .and_then(|response| response.candidates.as_ref())
            .and_then(|candidates| candidates.first())
            .and_then(|candidate| candidate.content.as_ref())
        else {
            return;
        };
        for part in &content.parts {
            self.emit_part(part).await;
        }
    }

    /// Emit one candidate part: reasoning as thinking deltas, text as answer
    /// deltas, function calls through the standard ToolUse events, and thought
    /// signatures either attached to the call they belong to or held for the
    /// call in a later chunk.
    async fn emit_part(&mut self, part: &GeminiPart) {
        let part_signature = part
            .thought_signature
            .as_ref()
            .filter(|sig| !sig.is_empty())
            .cloned();
        if let Some(text) = part.text.as_ref().filter(|text| !text.is_empty()) {
            self.produced_output = true;
            // A reasoning part's text is thinking, never answer text. Sending it
            // as a TextDelta would splice the model's private reasoning into the
            // reply.
            let event = if part.is_thought() {
                StreamEvent::ThinkingDelta(text.clone())
            } else {
                StreamEvent::TextDelta(text.clone())
            };
            let _ = self.tx.send(Ok(event)).await;
        }
        if let Some(function_call) = part.function_call.as_ref() {
            self.produced_output = true;
            let signature = part_signature
                .clone()
                .or_else(|| self.pending_signature.take());
            let raw_call_id = function_call
                .id
                .clone()
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            let call_id = jcode_message_types::sanitize_tool_id(&raw_call_id);
            let _ = self
                .tx
                .send(Ok(StreamEvent::ToolUseStart {
                    id: call_id,
                    name: function_call.name.clone(),
                }))
                .await;
            let _ = self
                .tx
                .send(Ok(StreamEvent::ToolInputDelta(
                    function_call.args.to_string(),
                )))
                .await;
            let _ = self.tx.send(Ok(StreamEvent::ToolUseEnd)).await;
            if let Some(signature) = signature {
                let _ = self
                    .tx
                    .send(Ok(StreamEvent::ToolUseSignature(signature)))
                    .await;
            }
        } else if let Some(signature) = part_signature {
            // Standalone signature part; remember it for the next function call
            // in this candidate (it can arrive in a later chunk than its text).
            self.pending_signature = Some(signature);
        }
    }

    /// Flush a trailing thought signature that no function call consumed. It is
    /// still an opaque reasoning signal, so surface it as a
    /// ThinkingSignatureDelta for reasoning-aware consumers and the
    /// provider-doctor reasoning probe.
    async fn flush(&mut self) {
        if let Some(signature) = self.pending_signature.take() {
            let _ = self
                .tx
                .send(Ok(StreamEvent::ThinkingSignatureDelta(signature)))
                .await;
        }
    }
}

/// Whether a candidate carries an answer the agent loop can act on: non-thought
/// text or a function call. Reasoning parts alone are never an answer, so a
/// turn that only thought and then stopped abnormally is still a dead turn.
fn candidate_has_answer(candidate: &GeminiCandidate) -> bool {
    candidate.content.as_ref().is_some_and(|content| {
        content.parts.iter().any(|part| {
            !part.is_thought()
                && (part.function_call.is_some()
                    || part.text.as_deref().is_some_and(|text| !text.is_empty()))
        })
    })
}

/// Reassemble the chunks of one SSE stream into the unary response shape.
///
/// The caller's validation (`is_retryable_empty_turn`,
/// `is_pseudo_tool_call_turn`, finish reason) inspects a whole response, so the
/// streamed parts and metadata are folded back into one.
#[derive(Default)]
struct AssembledResponse {
    trace_id: Option<String>,
    model_version: Option<String>,
    parts: Vec<GeminiPart>,
    finish_reason: Option<String>,
    finish_message: Option<String>,
    usage_metadata: Option<GeminiUsageMetadata>,
    prompt_feedback: Option<GeminiPromptFeedback>,
}

impl AssembledResponse {
    fn ingest(&mut self, chunk: &CodeAssistGenerateResponse) {
        if self.trace_id.is_none() {
            self.trace_id = chunk.trace_id.clone();
        }
        let Some(response) = chunk.response.as_ref() else {
            return;
        };
        if let Some(model) = response
            .model_version
            .as_ref()
            .filter(|model| !model.trim().is_empty())
        {
            self.model_version = Some(model.clone());
        }
        if let Some(usage) = response.usage_metadata.as_ref() {
            self.usage_metadata = Some(usage.clone());
        }
        if let Some(feedback) = response.prompt_feedback.as_ref() {
            self.prompt_feedback = Some(feedback.clone());
        }
        let Some(candidate) = response
            .candidates
            .as_ref()
            .and_then(|candidates| candidates.first())
        else {
            return;
        };
        if let Some(reason) = candidate
            .finish_reason
            .as_ref()
            .filter(|reason| !reason.trim().is_empty())
        {
            self.finish_reason = Some(reason.clone());
        }
        if let Some(message) = candidate
            .finish_message
            .as_ref()
            .filter(|message| !message.trim().is_empty())
        {
            self.finish_message = Some(message.clone());
        }
        if let Some(content) = candidate.content.as_ref() {
            for part in &content.parts {
                self.push_part(part.clone());
            }
        }
    }

    /// Streamed text arrives one delta per chunk. Merge adjacent text parts so
    /// the assembled response reads like the unary one, which matters because
    /// the pseudo-tool-call check inspects a part's full text. Reasoning parts
    /// are kept out of that merge so the joined answer text is answer text only.
    fn push_part(&mut self, part: GeminiPart) {
        let is_plain_text = part.text.is_some()
            && !part.is_thought()
            && part.function_call.is_none()
            && part.function_response.is_none()
            && part.inline_data.is_none()
            && part.thought_signature.is_none();
        if is_plain_text
            && let Some(previous) = self.parts.last_mut()
            && !previous.is_thought()
            && previous.function_call.is_none()
            && previous.function_response.is_none()
            && previous.inline_data.is_none()
            && let (Some(previous_text), Some(text)) =
                (previous.text.as_mut(), part.text.as_deref())
        {
            previous_text.push_str(text);
            return;
        }
        self.parts.push(part);
    }

    fn into_response(self) -> CodeAssistGenerateResponse {
        let has_candidate_content =
            !self.parts.is_empty() || self.finish_reason.is_some() || self.finish_message.is_some();
        CodeAssistGenerateResponse {
            trace_id: self.trace_id,
            response: Some(VertexGenerateContentResponse {
                model_version: self.model_version,
                candidates: has_candidate_content.then(|| {
                    vec![GeminiCandidate {
                        content: Some(jcode_provider_gemini::GeminiContent {
                            role: "model".to_string(),
                            parts: self.parts,
                        }),
                        finish_reason: self.finish_reason,
                        finish_message: self.finish_message,
                    }]
                }),
                prompt_feedback: self.prompt_feedback,
                usage_metadata: self.usage_metadata,
            }),
        }
    }
}

fn canonical_payload(request: &CodeAssistGenerateRequest) -> Value {
    let mut payload = json!({
        "model": &request.model,
        "tool_config": &request.request.tool_config,
    });
    let Value::Object(object) = &mut payload else {
        return Value::Null;
    };
    object.insert(
        "contents".into(),
        serde_json::to_value(&request.request.contents).unwrap_or(Value::Null),
    );
    object.insert(
        "system_instruction".into(),
        request
            .request
            .system_instruction
            .as_ref()
            .and_then(|value| serde_json::to_value(value).ok())
            .unwrap_or(Value::Null),
    );
    object.insert(
        "tools".into(),
        request
            .request
            .tools
            .as_ref()
            .and_then(|value| serde_json::to_value(value).ok())
            .unwrap_or(Value::Null),
    );
    payload
}

// Keep diagnostic JSON trees in this synchronous frame, never across HTTP awaits.
fn log_canonical_input(model: &str, request: &CodeAssistGenerateRequest) {
    let payload = canonical_payload(request);
    let items = payload["contents"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    jcode_provider_core::fingerprint::log_provider_canonical_input(
        "antigravity",
        model,
        "gemini_generate_content",
        &payload,
        items,
        payload
            .get("system_instruction")
            .filter(|value| !value.is_null()),
        payload.get("tools").filter(|value| !value.is_null()),
        request.request.tools.as_ref().map(Vec::len),
        &[
            (
                "session_id_present",
                request.request.session_id.is_some().to_string(),
            ),
            ("project_present", (!request.project.is_empty()).to_string()),
        ],
    );
}

#[cfg(test)]
mod canonical_input_tests {
    use super::*;
    use jcode_provider_gemini::{GeminiContent, GeminiFunctionDeclaration, GeminiPart, GeminiTool};

    #[test]
    fn canonical_payload_preserves_exact_schema_hashes_nulls_and_counts() {
        for variant in 0..3 {
            let content = GeminiContent {
                role: "user".into(),
                parts: vec![GeminiPart {
                    text: Some("hello 雪".into()),
                    ..Default::default()
                }],
            };
            let request = CodeAssistGenerateRequest {
                model: "fixture-model".into(),
                project: "project".into(),
                user_prompt_id: "volatile".into(),
                request: VertexGenerateContentRequest {
                    contents: vec![content.clone()],
                    system_instruction: (variant > 0).then(|| content.clone()),
                    tools: match variant {
                        0 => None,
                        1 => Some(vec![]),
                        _ => Some(vec![GeminiTool {
                            function_declarations: vec![GeminiFunctionDeclaration {
                                name: "lookup".into(),
                                description: "find".into(),
                                parameters: json!({"type": "object", "properties": {"q": {"type": "string"}}}),
                            }],
                        }]),
                    },
                    tool_config: (variant > 0).then_some(GeminiToolConfig {
                        function_calling_config: GeminiFunctionCallingConfig { mode: "AUTO" },
                    }),
                    session_id: Some("session".into()),
                    generation_config: None,
                },
            };
            let original_wire = serde_json::to_vec(&request).unwrap();
            let contents = serde_json::to_value(&request.request.contents).unwrap();
            let system = request
                .request
                .system_instruction
                .as_ref()
                .map(|value| serde_json::to_value(value).unwrap());
            let tools = request
                .request
                .tools
                .as_ref()
                .map(|value| serde_json::to_value(value).unwrap());
            let legacy = json!({"model": request.model, "contents": contents, "system_instruction": system.as_ref(), "tools": tools.as_ref(), "tool_config": request.request.tool_config});
            let payload = canonical_payload(&request);
            assert_eq!(
                serde_json::to_vec(&payload).unwrap(),
                serde_json::to_vec(&legacy).unwrap()
            );
            assert_eq!(payload.as_object().unwrap().len(), 5);
            assert!(!payload.to_string().contains("volatile"));
            assert_eq!(payload["contents"].as_array().unwrap().len(), 1);
            assert_eq!(payload["system_instruction"].is_null(), variant == 0);
            assert_eq!(payload["tools"].is_null(), variant == 0);
            assert_eq!(
                request.request.tools.as_ref().map(Vec::len),
                match variant {
                    0 => None,
                    1 => Some(0),
                    _ => Some(1),
                }
            );
            let hash = jcode_provider_core::fingerprint::stable_hash_json;
            assert_eq!(hash(&payload), hash(&legacy));
            assert_eq!(hash(&payload["contents"]), hash(&contents));
            assert_eq!(
                payload
                    .get("system_instruction")
                    .filter(|value| !value.is_null())
                    .map(hash),
                system.as_ref().map(hash)
            );
            assert_eq!(
                payload
                    .get("tools")
                    .filter(|value| !value.is_null())
                    .map(hash),
                tools.as_ref().map(hash)
            );
            log_canonical_input("fixture-model", &request);
            assert_eq!(serde_json::to_vec(&request).unwrap(), original_wire);
        }
    }
}

impl Default for AntigravityProvider {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl Provider for AntigravityProvider {
    async fn complete(
        &self,
        messages: &[Message],
        _tools: &[ToolDefinition],
        system: &str,
        _resume_session_id: Option<&str>,
    ) -> Result<EventStream> {
        let model = self
            .model
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone();
        let messages = messages.to_vec();
        let tools = _tools.to_vec();
        let system = system.to_string();
        let resume_session_id = _resume_session_id.map(str::to_string);
        let provider = self.clone();
        let (tx, rx) = mpsc::channel::<Result<jcode_message_types::StreamEvent>>(100);

        tokio::spawn(async move {
            if let Some(binary) = provider.agy_binary.clone() {
                let _ = tx
                    .send(Ok(StreamEvent::ConnectionType {
                        connection: "acp".to_string(),
                    }))
                    .await;
                let requested = (model != DEFAULT_MODEL).then(|| model.clone());
                if let Err(err) = transport::run_turn(
                    &binary,
                    requested.as_deref(),
                    &system,
                    &messages,
                    tx.clone(),
                )
                .await
                {
                    let _ = tx.send(Err(err)).await;
                }
                return;
            }
            let _ = tx
                .send(Ok(StreamEvent::ConnectionType {
                    connection: "https".to_string(),
                }))
                .await;
            let _ = tx
                .send(Ok(StreamEvent::ConnectionPhase {
                    phase: ConnectionPhase::Authenticating,
                }))
                .await;
            let _ = tx
                .send(Ok(StreamEvent::ConnectionPhase {
                    phase: ConnectionPhase::WaitingForResponse,
                }))
                .await;
            // Gemini-3 function calls carry an opaque `thoughtSignature` that the
            // Cloud Code backend requires on replay. `build_contents` carries the
            // most recent real signature forward, but a history where *nothing*
            // was ever signed (imported/pre-signature sessions, or synthesized
            // calls from a route that never emits signatures) has none to carry,
            // and 400s on every single turn with no way out (issues #482, #518).
            // Self-heal the way the Anthropic runtime does for rejected reasoning
            // fields: on that specific error, retry once with tool calls
            // downgraded to plain text. Content is preserved, the turn completes,
            // and the model re-signs its new calls.
            // Gemini-3 function calls carry an opaque `thoughtSignature` that the
            // Cloud Code backend requires on replay. `build_contents` carries the
            // most recent real signature forward, but a history where *nothing*
            // was ever signed (imported/pre-signature sessions, or synthesized
            // calls from a route that never emits signatures) has none to carry,
            // and 400s on every single turn with no way out (issues #482, #518).
            // Self-heal the way the Anthropic runtime does for rejected reasoning
            // fields: on that specific error, retry once with tool calls
            // downgraded to plain text. Content is preserved, the turn completes,
            // and the model re-signs its new calls.
            let mut signature_policy = jcode_provider_gemini::SignaturePolicy::ReplayCarriedForward;
            // Gemini-3 thinking models intermittently return an empty
            // `MALFORMED_FUNCTION_CALL` turn (pseudo-code instead of a clean
            // functionCall). It is transient, so transparently re-request a few
            // times before surfacing it; this turns a frequent hard failure into a
            // near-always-successful turn without the agent loop seeing the blip.
            // The retries force function-calling mode `ANY` so the model must emit
            // a real functionCall rather than the pseudo-code that failed.
            //
            // The unsigned-history fallback contains a deliberately distinctive
            // marker that Gemini 3 Flash can imitate as fresh assistant text,
            // making the session look productive while no tool is dispatched
            // (#845). Never execute or render that pseudo-call: retry exactly once
            // with native function calling forced, then fail clearly below.
            let mut malformed_retries = 0u8;
            const MAX_MALFORMED_RETRIES: u8 = 2;
            let mut pseudo_retries = 0u8;
            const MAX_NATIVE_RETRIES: u32 = 3;
            let mut force_function_call = false;
            let mut retries = 0u32;
            let attempt = loop {
                let attempt = match provider
                    .attempt_generate_content(
                        &tx,
                        &model,
                        &messages,
                        &tools,
                        &system,
                        resume_session_id.as_deref(),
                        force_function_call,
                        &mut signature_policy,
                    )
                    .await
                {
                    Ok(attempt) => attempt,
                    Err(err) => {
                        let _ = tx.send(Err(err)).await;
                        return;
                    }
                };
                let empty_turn = is_retryable_empty_turn(&attempt.response);
                let pseudo_call =
                    jcode_provider_antigravity::is_pseudo_tool_call_turn(&attempt.response);
                if empty_turn && malformed_retries < MAX_MALFORMED_RETRIES {
                    malformed_retries += 1;
                } else if pseudo_call && pseudo_retries == 0 {
                    pseudo_retries += 1;
                } else {
                    break attempt;
                }
                force_function_call = true;
                // Output was already streamed to the agent loop, so it must
                // discard the partial attempt before the retry replays.
                if attempt.produced_output {
                    retries += 1;
                    let _ = tx
                        .send(Ok(StreamEvent::RetryRollback {
                            attempt: retries + 1,
                            max: MAX_NATIVE_RETRIES,
                        }))
                        .await;
                }
            };
            if jcode_provider_antigravity::is_pseudo_tool_call_turn(&attempt.response) {
                let _ = tx
                    .send(Err(anyhow::anyhow!(
                        "Antigravity returned a textual pseudo-tool call after a forced native-call retry; start a new turn or choose another model"
                    )))
                    .await;
                return;
            }
            let Some(candidate) = attempt
                .response
                .response
                .and_then(|r| r.candidates)
                .and_then(|mut c| c.drain(..).next())
            else {
                let _ = tx
                    .send(Err(anyhow::anyhow!(
                        "Antigravity returned no candidates for generateContent"
                    )))
                    .await;
                return;
            };

            // An abnormal finish (typically Gemini-3's intermittent
            // `MALFORMED_FUNCTION_CALL`, where the model writes pseudo-code rather
            // than a valid functionCall) that yielded no text and no tool call is a
            // dead turn: surface it as a retryable error instead of a silent empty
            // `MessageEnd` that looks like the agent gave up. `STOP`/`MAX_TOKENS`
            // are normal terminal reasons and are left to flow through as usual.
            if !candidate_has_answer(&candidate) {
                let abnormal = candidate
                    .finish_reason
                    .as_deref()
                    .map(|reason| {
                        !matches!(
                            reason.to_ascii_uppercase().as_str(),
                            "STOP" | "MAX_TOKENS" | "FINISH_REASON_UNSPECIFIED" | ""
                        )
                    })
                    .unwrap_or(false);
                if abnormal {
                    let reason = candidate.finish_reason.as_deref().unwrap_or("unknown");
                    let detail = candidate
                        .finish_message
                        .as_deref()
                        .filter(|msg| !msg.trim().is_empty())
                        .map(|msg| format!(": {}", jcode_base::util::truncate_str(msg.trim(), 300)))
                        .unwrap_or_default();
                    let _ = tx
                        .send(Err(anyhow::anyhow!(
                            "Antigravity returned no usable output (finish_reason={reason}){detail}"
                        )))
                        .await;
                    return;
                }
            }

            let _ = tx
                .send(Ok(StreamEvent::MessageEnd {
                    stop_reason: candidate.finish_reason.clone(),
                }))
                .await;
        });

        Ok(Box::pin(ReceiverStream::new(rx)))
    }

    fn name(&self) -> &'static str {
        "antigravity"
    }

    fn model(&self) -> String {
        self.model
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }

    fn set_model(&self, model: &str) -> Result<()> {
        // `--provider antigravity` uses this runtime directly, so session
        // restore hands it the routing spec `antigravity:<model>` rather than a
        // bare id. See `strip_own_model_prefix`: keeping the prefix made every
        // resumed turn 404.
        let trimmed = jcode_provider_core::strip_own_model_prefix(model, "antigravity:");
        // Antigravity runs on the OpenAI-format runtime, so a session persisted
        // by the headless `jcode run --provider antigravity -m <model>` path can
        // record the folded route-free provider key `openai`. Restoring that
        // session hands us the routing spec `openai:<model>`, which no backend
        // has ever heard of (it answers HTTP 404 "Requested entity was not
        // found."). Peel any known routing prefix so only a bare backend id is
        // ever stored or sent.
        let trimmed = match jcode_provider_core::explicit_model_provider_prefix(trimmed) {
            Some((_, _, rest)) => rest.trim(),
            None => trimmed,
        };
        if trimmed.is_empty() {
            anyhow::bail!("Antigravity model cannot be empty");
        }
        *self
            .model
            .write()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = trimmed.to_string();
        Ok(())
    }

    fn available_models(&self) -> Vec<&'static str> {
        AVAILABLE_MODELS.to_vec()
    }

    fn available_models_display(&self) -> Vec<String> {
        let catalog = self.fetched_catalog();
        merge_antigravity_model_ids(
            catalog
                .into_iter()
                .map(|model| model.id)
                .chain(std::iter::once(self.model())),
        )
    }

    fn available_models_for_switching(&self) -> Vec<String> {
        self.available_models_display()
    }

    fn model_routes(&self) -> Vec<jcode_provider_core::ModelRoute> {
        let catalog = self.fetched_catalog();
        if !catalog.is_empty() {
            return catalog
                .into_iter()
                .map(|model| jcode_provider_core::ModelRoute {
                    model: model.id.clone(),
                    provider: "Antigravity".to_string(),
                    api_method: "https".to_string(),
                    available: model.available,
                    detail: catalog_model_detail(&model),
                    usage: None,
                    cheapness: None,
                })
                .collect();
        }

        self.available_models_display()
            .into_iter()
            .map(|model| jcode_provider_core::ModelRoute {
                model,
                provider: "Antigravity".to_string(),
                api_method: "https".to_string(),
                available: true,
                detail: "fallback catalog".to_string(),
                usage: None,
                cheapness: None,
            })
            .collect()
    }

    fn on_auth_changed(&self) {
        let provider = self.clone();
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                if provider.prefetch_models().await.is_ok() {
                    jcode_base::bus::Bus::global().publish_models_updated();
                }
            });
        }
    }

    async fn prefetch_models(&self) -> Result<()> {
        match self.fetch_available_models().await {
            Ok(snapshot) => {
                if !snapshot.models.is_empty() {
                    jcode_base::logging::info(&format!(
                        "Discovered Antigravity models: {}{}",
                        snapshot
                            .models
                            .iter()
                            .map(|model| model.id.as_str())
                            .collect::<Vec<_>>()
                            .join(", "),
                        snapshot
                            .default_model_id
                            .as_deref()
                            .map(|id| format!(" (default: {id})"))
                            .unwrap_or_default()
                    ));
                    // The ACP catalog has no quota fields, so it must not replace the native cache.
                    if self.uses_native_route() {
                        Self::persist_catalog(&snapshot);
                    }
                    if let Some(default_model_id) = snapshot.default_model_id.clone() {
                        *self
                            .backend_default_model
                            .write()
                            .unwrap_or_else(|poisoned| poisoned.into_inner()) =
                            Some(default_model_id);
                    }
                    *self
                        .fetched_catalog
                        .write()
                        .unwrap_or_else(|poisoned| poisoned.into_inner()) = snapshot.models;
                }
            }
            Err(err) => {
                jcode_base::logging::warn(&format!(
                    "Antigravity model catalog refresh failed; keeping fallback list: {}",
                    err
                ));
                return Err(err);
            }
        }

        Ok(())
    }

    fn context_window(&self) -> usize {
        let selected = self.model();
        let resolved = self.resolve_model_for_request(&selected);
        let catalog = self.fetched_catalog();
        // Use this route's limit and resolve aliases just as inference does.
        let limit_for = |id: &str| {
            catalog
                .iter()
                .find(|entry| entry.id == id)
                .and_then(|entry| entry.max_tokens)
                .and_then(|limit| usize::try_from(limit).ok())
                .filter(|limit| *limit > 0)
        };
        limit_for(&resolved)
            .or_else(|| limit_for(&selected))
            .or_else(|| {
                jcode_provider_core::models::context_limit_for_model_with_provider(
                    &resolved,
                    Some("antigravity"),
                )
            })
            .unwrap_or(jcode_provider_core::models::DEFAULT_CONTEXT_LIMIT)
    }

    fn supports_image_input(&self) -> bool {
        // The opt-in `agy` ACP transcript transport flattens non-text blocks to
        // "[image omitted]", so images only survive on the native
        // generateContent route. There, Gemini and Claude both accept
        // `inlineData` image parts; the gpt-oss OpenAI-compatible bridge does
        // not, so clamping stays off for it.
        if self.agy_binary.is_some() {
            return false;
        }
        let selected = self.model();
        let resolved = self.resolve_model_for_request(&selected);
        model_is_gemini(&resolved) || model_is_claude(&resolved)
    }

    fn supports_compaction(&self) -> bool {
        // No native server-side compaction exists for this provider, so jcode's
        // own summary compaction is the only thing standing between a long
        // session and a hard context-limit rejection. Returning `false` here
        // disabled the entire compaction block in `Agent::messages_for_provider`
        // — including the emergency hard-compact and payload truncation at the
        // critical threshold — leaving these sessions with no safety net at all.
        true
    }

    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(Self {
            client: self.client.clone(),
            model: Arc::new(RwLock::new(self.model())),
            fetched_catalog: self.fetched_catalog.clone(),
            backend_default_model: self.backend_default_model.clone(),
            agy_binary: self.agy_binary.clone(),
        })
    }
}

#[cfg(test)]
#[path = "antigravity_tests.rs"]
mod antigravity_tests;
