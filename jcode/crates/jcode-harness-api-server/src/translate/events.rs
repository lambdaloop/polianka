//! Legacy daemon event to API frame translation.

use super::*;

impl BridgeState {
    /// Translate one legacy server event (raw JSON) into API frames.
    pub fn legacy_event_to_api(&mut self, event: &Value) -> Vec<ServerFrame> {
        if !self.msg_ids {
            return self.legacy_event_to_api_base(event);
        }
        match event["type"].as_str().unwrap_or("") {
            "ack" => {
                let extra = self.msg_on_ack(event["id"].as_u64().unwrap_or(0));
                let mut frames = self.legacy_event_to_api_base(event);
                if !extra.is_empty() {
                    frames.retain(|f| !matches!(f.event, ApiEvent::MessageAccepted { .. }));
                    frames.extend(extra);
                }
                frames
            }
            "soft_interrupt_injected" => {
                let ids: Vec<String> = event["client_ids"]
                    .as_array()
                    .map(|a| {
                        a.iter()
                            .filter_map(|v| v.as_str().map(str::to_string))
                            .collect()
                    })
                    .unwrap_or_default();
                let mut frames = self.legacy_event_to_api_base(event);
                frames.extend(self.msg_on_injected(&ids));
                frames
            }
            "soft_interrupts_cancelled" => {
                let ids: Vec<String> = event["cancelled"]
                    .as_array()
                    .map(|a| {
                        a.iter()
                            .filter_map(|v| v.as_str().map(str::to_string))
                            .collect()
                    })
                    .unwrap_or_default();
                let mut frames = self.legacy_event_to_api_base(event);
                frames.extend(self.msg_discard_ids(&ids, "cancelled"));
                frames
            }
            _ => self.legacy_event_to_api_base(event),
        }
    }

    fn legacy_event_to_api_base(&mut self, event: &Value) -> Vec<ServerFrame> {
        match event["type"].as_str().unwrap_or("") {
            "turn_state" => {
                if self.turn_fence.state(event) {
                    self.observed_turn_active = self.turn_fence.active();
                    self.activity_version += 1;
                }
                vec![]
            }
            "turn_started" => {
                if self.turn_fence.start(&event["identity"]) {
                    self.observed_turn_active = true;
                    self.activity_version += 1;
                }
                vec![]
            }
            "turn_event" => {
                if !self.turn_fence.accepts(&event["identity"])
                    && !(event["event"]["type"] == "interrupted"
                        && self.turn_fence.is_latest(&event["identity"]))
                {
                    return vec![];
                }
                let payload = &event["event"];
                if matches!(
                    payload["type"].as_str(),
                    Some("turn_event" | "turn_started" | "turn_state")
                ) {
                    return vec![];
                }
                let frames = self.legacy_event_to_api_inner(payload);
                if matches!(payload["type"].as_str(), Some("done" | "error")) {
                    self.turn_fence.complete();
                }
                frames
            }
            "done" | "error" if self.turn_fence.scoped() => {
                // Control response handlers still need their legacy terminal.
                let id = event["id"].as_u64().unwrap_or(0);
                if self.pending_message_id == Some(id) {
                    if !self.turn_fence.active() {
                        return self.legacy_event_to_api_inner(event);
                    }
                    if event["type"] == "error" {
                        self.pending_message_id = None;
                        return vec![ServerFrame::event(ApiEvent::Error {
                            code: ErrorCode::Internal,
                            message: event["message"].as_str().unwrap_or("").to_string(),
                        })];
                    }
                }
                if event["type"] == "error"
                    && let Some(index) = self
                        .pending_simple
                        .iter()
                        .position(|(pending_id, _, _)| *pending_id == id)
                {
                    let (_, api_id, _) = self.pending_simple.remove(index);
                    self.pending_control_done_ids.remove(&id);
                    self.pending_activity_snapshots.remove(&id);
                    return vec![ServerFrame::reply(
                        api_id,
                        ApiEvent::Error {
                            code: ErrorCode::Internal,
                            message: event["message"].as_str().unwrap_or("").to_string(),
                        },
                    )];
                }
                if self.pending_control_done_ids.contains(&id)
                    || self.pending_simple.iter().any(|(pending_id, _, kind)| {
                        *pending_id == id && *kind == SimpleKind::OkOnDone
                    })
                    || self.pending_attach_subscribe_id == Some(id)
                    || self
                        .pending_attach_id
                        .as_ref()
                        .is_some_and(|(state_id, _, _)| *state_id == id)
                {
                    let active = self.observed_turn_active;
                    let frames = self.legacy_event_to_api_inner(event);
                    self.observed_turn_active = active;
                    frames
                } else {
                    vec![]
                }
            }
            "interrupted"
            | "text_delta"
            | "text_replace"
            | "text_suffix_replace"
            | "reasoning_delta"
            | "reasoning_done"
            | "tool_start"
            | "tool_input"
            | "tool_exec"
            | "tool_done"
            | "connection_phase"
            | "status_detail"
                if self.turn_fence.scoped() =>
            {
                vec![]
            }
            "state" if self.turn_fence.scoped() => {
                let mut snapshot = event.clone();
                snapshot["is_processing"] = Value::Bool(self.turn_fence.active());
                self.legacy_event_to_api_inner(&snapshot)
            }
            _ => self.legacy_event_to_api_inner(event),
        }
    }

    fn legacy_event_to_api_inner(&mut self, event: &Value) -> Vec<ServerFrame> {
        let history_activity = if self.turn_fence.scoped() {
            Some(self.turn_fence.active())
        } else {
            event["activity"]["is_processing"].as_bool()
        };
        let kind = event["type"].as_str().unwrap_or("");
        if kind == "runtime_command_result" {
            let Some(api_id) = self.take_simple(
                event["id"].as_u64().unwrap_or(0),
                SimpleKind::RuntimeCommand,
            ) else {
                return vec![];
            };
            let Ok(command) = serde_json::from_value(event["command"].clone()) else {
                return vec![ServerFrame::reply(
                    api_id,
                    ApiEvent::Error {
                        code: ErrorCode::Internal,
                        message: "Invalid runtime command response".into(),
                    },
                )];
            };
            return vec![ServerFrame::reply(
                api_id,
                ApiEvent::RuntimeCommandResult {
                    session_id: self.session_id.clone().unwrap_or_default(),
                    command,
                    data: event["data"].clone(),
                    message: event["message"].as_str().unwrap_or("").into(),
                },
            )];
        }
        // Filter stale owner callbacks before updating any turn/text state.
        if kind == "tool_call"
            && (self.session_id.is_none()
                || event["session_id"].as_str() != self.session_id.as_deref())
        {
            return vec![];
        }
        let session = |state: &Self| state.session_id.clone().unwrap_or_default();
        if self.text_response_ended
            && matches!(
                kind,
                "text_delta" | "reasoning_delta" | "tool_start" | "tool_exec" | "tool_call"
            )
        {
            // A new response or execution commits the previous provider
            // attempt. Do not retract it if the next response retries before
            // producing any text (reasoning/tool output is replay-visible too).
            self.text_attempt.clear();
            self.text_response_ended = false;
        }
        if matches!(
            kind,
            "text_delta" | "reasoning_delta" | "tool_start" | "tool_exec" | "tool_call"
        ) || (kind == "connection_phase"
            && event["phase"].as_str().is_some_and(|phase| {
                matches!(
                    phase,
                    "authenticating"
                        | "connecting"
                        | "sending request"
                        | "waiting for response"
                        | "streaming"
                ) || phase.starts_with("retrying (")
            }))
        {
            self.observed_turn_active = true;
            self.activity_version += 1;
        }
        let mut frames = match kind {
            "tools" => {
                let id = event["id"].as_u64().unwrap_or(0);
                let Some(api_id) = self.take_simple(id, SimpleKind::Tools) else {
                    return vec![];
                };
                let reply = match serde_json::from_value(event["tools"].clone()) {
                    Ok(tools) => ApiEvent::Tools {
                        session_id: session(self),
                        tools,
                    },
                    Err(error) => ApiEvent::Error {
                        code: ErrorCode::Internal,
                        message: format!("invalid daemon tools response: {error}"),
                    },
                };
                vec![ServerFrame::reply(api_id, reply)]
            }
            "tool_call" => {
                // A custom call is an execution request, not a tool-start update.
                // Do not manufacture empty identifiers from malformed events.
                let (Some(call_id), Some(name), Some(input), Some(session_id)) = (
                    event["call_id"].as_str(),
                    event["name"].as_str(),
                    event.get("input"),
                    event["session_id"].as_str(),
                ) else {
                    return vec![];
                };
                // The callback owner may have switched attachments since this
                // event was queued. Never run another session's input using
                // the newly attached session's handler.
                if self.session_id.as_deref() != Some(session_id) {
                    return vec![];
                }
                vec![ServerFrame::event(ApiEvent::ToolCall {
                    session_id: session_id.to_string(),
                    call_id: call_id.to_string(),
                    name: name.to_string(),
                    input: input.clone(),
                })]
            }

            "session" => {
                let session_id = event["session_id"].as_str().unwrap_or("").to_string();
                // `session` is a broadcast lifecycle notification. The daemon
                // sends it for other live sessions too, so it cannot identify
                // which session this connection is attached to. Attachment
                // identity comes from the correlated `state` reply below.
                // Treating this broadcast as connection state made a panel for
                // session A start rejecting its own commands after session B
                // announced itself.
                vec![ServerFrame::event(ApiEvent::SessionStatus {
                    session_id,
                    status: "attached".into(),
                    pending_soft_interrupts: None,
                })]
            }
            "state" => {
                let session_id = event["session_id"].as_str().unwrap_or("").to_string();
                let id = event["id"].as_u64().unwrap_or(0);
                if let Some((state_id, api_id, requested_session)) = &self.pending_attach_id
                    && *state_id == id
                    && requested_session
                        .as_deref()
                        .is_none_or(|requested| requested == session_id)
                {
                    let api_id = *api_id;
                    self.pending_attach_id = None;
                    self.pending_attach_subscribe_id = None;
                    // `state` snapshots can also be broadcast for other live
                    // sessions. Only the reply correlated with this connection's
                    // attach request establishes its identity. Otherwise opening
                    // a second panel can retarget the first panel's bridge and
                    // make its next command fail with a wrong-session error.
                    if !session_id.is_empty()
                        && let Some(key) = self.pending_idem_key.take()
                    {
                        Self::idem_record(&key, &session_id);
                    }
                    let stale_close = if self.msg_ids && !session_id.is_empty() {
                        self.msg_close_stale(&session_id)
                    } else {
                        Vec::new()
                    };
                    if !session_id.is_empty() {
                        if self
                            .session_id
                            .as_ref()
                            .is_some_and(|old| old != &session_id)
                        {
                            self.available_models.clear();
                            self.available_routes.clear();
                            self.current_model = None;
                            self.current_provider = None;
                            self.current_effort = None;
                            self.current_credential = None;
                            self.current_account = None;
                            self.model_catalog_loaded = false;
                        }
                        if self.session_id.as_deref() != Some(&session_id) {
                            self.text_message_id = None;
                            self.text_attempt.clear();
                        }
                        self.session_id = Some(session_id.clone());
                    }
                    let fresh_activity =
                        self.pending_activity_snapshots.remove(&id) == Some(self.activity_version);
                    if fresh_activity {
                        self.observed_turn_active =
                            event["is_processing"].as_bool().unwrap_or(false);
                    }
                    let metadata = Self::resolve_session_metadata(&session_id);
                    // New sessions persist nothing until the first prompt.
                    let working_dir = metadata
                        .as_ref()
                        .and_then(|metadata| metadata.working_dir.clone())
                        .or_else(|| self.pending_create_dir.take())
                        .or_else(|| self.session_dirs.get(&session_id).cloned());
                    self.pending_create_dir = None;
                    if let Some(dir) = &working_dir
                        && !session_id.is_empty()
                    {
                        self.session_dirs
                            .entry(session_id.clone())
                            .or_insert_with(|| dir.clone());
                    }
                    let mut frames = vec![ServerFrame::reply(
                        api_id,
                        ApiEvent::Attached {
                            session: SessionInfo {
                                user_connected: self.user_connected_sessions.contains(&session_id),
                                edit_stats: None,
                                parent_session_id: None,
                                agent_label: None,
                                swarm_status: None,
                                transcript_bytes: Self::transcript_bytes(&session_id),
                                saved: metadata.as_ref().is_some_and(|value| value.saved),
                                updated_at_ms: metadata
                                    .as_ref()
                                    .and_then(|value| value.updated_at_ms)
                                    .or_else(|| {
                                        Self::session_modified_ms(&session_id)
                                            .map(|value| value as i64)
                                    }),
                                last_active_at_ms: metadata
                                    .as_ref()
                                    .and_then(|value| value.last_active_at_ms),
                                session_id: session_id.clone(),
                                working_dir,
                                title: metadata
                                    .as_ref()
                                    .and_then(PersistedSessionMetadata::display_title),
                                status: if event["is_processing"].as_bool().unwrap_or(false) {
                                    "processing".into()
                                } else {
                                    "idle".into()
                                },
                                archived: false,
                                archived_at_ms: None,
                                save_label: metadata
                                    .as_ref()
                                    .and_then(PersistedSessionMetadata::save_label),
                            },
                        },
                    )];
                    if let Some(snapshot) = event.get("side_panel") {
                        frames.extend(Self::side_panel_frame(&session_id, snapshot));
                    }
                    if let Some(snapshot) = event.get("applets") {
                        frames.extend(Self::applet_frame(&session_id, snapshot));
                    }
                    if fresh_activity {
                        frames.push(ServerFrame::event(ApiEvent::SessionStatus {
                            session_id,
                            status: if self.observed_turn_active {
                                "running"
                            } else {
                                "idle"
                            }
                            .into(),
                            pending_soft_interrupts: event["pending_soft_interrupts"]
                                .as_u64()
                                .map(|count| count as u32),
                        }));
                    }
                    frames.extend(stale_close);
                    frames
                } else {
                    vec![]
                }
            }
            "text_delta" => {
                let text = event["text"].as_str().unwrap_or("").to_string();
                let message_id = if text.is_empty() {
                    self.text_message_id.clone()
                } else {
                    let id = self.text_message_id();
                    self.text_attempt.last_mut().unwrap().1.push_str(&text);
                    Some(id)
                };
                vec![ServerFrame::event(ApiEvent::TextDelta {
                    session_id: session(self),
                    text,
                    message_id,
                })]
            }
            "kv_cache_request" => {
                // Sent unconditionally immediately before complete_split, so
                // this is an actual provider-request boundary, not a status
                // heuristic. Late post-processing replacements precede it.
                let frames = self.finish_text();
                self.text_attempt.clear();
                self.text_response_ended = false;
                frames
            }
            "text_done" => self.finish_text(),
            "message_end" => {
                let frames = self.finish_text();
                // Post-processing can still replace wrapped-tool text after
                // MessageEnd. Retain it until the next response's first delta.
                self.text_response_ended = true;
                frames
            }
            "text_replace" => self.replace_text(event["text"].as_str().unwrap_or("")),
            "text_suffix_replace" => {
                match (event["old_text"].as_str(), event["new_text"].as_str()) {
                    (Some(old_text), Some(new_text)) => {
                        self.replace_text_suffix(old_text, new_text)
                    }
                    _ => vec![],
                }
            }
            "retry_rollback" => {
                let frames = self.replace_text("");
                self.text_message_id = None;
                self.text_attempt.clear();
                frames
            }
            "reasoning_delta" => vec![ServerFrame::event(ApiEvent::ReasoningDelta {
                session_id: session(self),
                text: event["text"].as_str().unwrap_or("").to_string(),
            })],
            "reasoning_done" => vec![ServerFrame::event(ApiEvent::ReasoningDone {
                session_id: session(self),
                duration_secs: event["duration_secs"].as_f64(),
            })],
            "connection_phase" => vec![ServerFrame::event(ApiEvent::ConnectionPhase {
                session_id: session(self),
                phase: event["phase"].as_str().unwrap_or("connecting").to_string(),
            })],
            // Argument streaming is not an assistant-message boundary.
            "tool_start" => vec![ServerFrame::event(ApiEvent::ToolStart {
                session_id: session(self),
                call_id: event["id"].as_str().unwrap_or("").to_string(),
                name: event["name"].as_str().unwrap_or("").to_string(),
            })],
            "tool_input" => vec![ServerFrame::event(ApiEvent::ToolInputDelta {
                session_id: session(self),
                call_id: event["id"].as_str().unwrap_or("").to_string(),
                delta: event["delta"].as_str().unwrap_or("").to_string(),
            })],
            "tool_exec" => {
                let mut frames = self.finish_text();
                frames.push(ServerFrame::event(ApiEvent::ToolExec {
                    session_id: session(self),
                    call_id: event["id"].as_str().unwrap_or("").to_string(),
                    name: event["name"].as_str().unwrap_or("").to_string(),
                }));
                frames
            }
            "tool_done" => vec![ServerFrame::event(ApiEvent::ToolDone {
                session_id: session(self),
                call_id: event["id"].as_str().unwrap_or("").to_string(),
                name: event["name"].as_str().unwrap_or("").to_string(),
                output: event["output"].as_str().unwrap_or("").to_string(),
                error: event["error"].as_str().map(str::to_string),
            })],
            "side_panel_state" => {
                let session_id = event["session_id"].as_str().or(self.session_id.as_deref());
                match (session_id, event.get("snapshot")) {
                    (Some(session_id), Some(snapshot)) if !snapshot.is_null() => {
                        Self::side_panel_frame(session_id, snapshot)
                            .into_iter()
                            .collect()
                    }
                    _ => vec![],
                }
            }
            "applet_state" => {
                let session_id = event["session_id"].as_str().or(self.session_id.as_deref());
                match (session_id, event.get("snapshot")) {
                    (Some(session_id), Some(snapshot)) if !snapshot.is_null() => {
                        Self::applet_frame(session_id, snapshot)
                            .into_iter()
                            .collect()
                    }
                    _ => vec![],
                }
            }
            "side_pane_images" => vec![ServerFrame::event(ApiEvent::SidePaneImages {
                session_id: event["session_id"]
                    .as_str()
                    .map(str::to_string)
                    .unwrap_or_else(|| session(self)),
                images: serde_json::from_value(event["images"].clone()).unwrap_or_default(),
            })],
            "tokens" => vec![ServerFrame::event(ApiEvent::TokenUsage {
                session_id: session(self),
                input: event["input"].as_u64().unwrap_or(0),
                output: event["output"].as_u64().unwrap_or(0),
                cache_read_input: event["cache_read_input"].as_u64(),
                cache_creation_input: event["cache_creation_input"].as_u64(),
                effective_budget: event["effective_budget"]
                    .as_u64()
                    .and_then(|n| usize::try_from(n).ok()),
            })],
            "kv_cache_miss" => vec![ServerFrame::event(ApiEvent::KvCacheMiss {
                session_id: session(self),
                reason: event["reason"].as_str().unwrap_or("unknown").to_string(),
                harness_caused: event["harness_caused"].as_bool().unwrap_or(false),
                missed_tokens: event["missed_tokens"].as_u64().unwrap_or(0),
                expected_tokens: event["expected_tokens"].as_u64().unwrap_or(0),
                read_tokens: event["read_tokens"].as_u64().unwrap_or(0),
                documented_cause: event["documented_cause"].as_str().map(str::to_string),
                message: event["message"]
                    .as_str()
                    .unwrap_or("KV cache miss")
                    .to_string(),
            })],
            "done" => {
                let id = event["id"].as_u64().unwrap_or(0);
                if let Some(api_id) = self.take_simple(id, SimpleKind::OkOnDone) {
                    self.pending_control_done_ids.remove(&id);
                    return vec![ServerFrame::reply(api_id, ApiEvent::Ok)];
                }
                if let Some(api_id) = self.take_simple(id, SimpleKind::Detach) {
                    self.pending_control_done_ids.remove(&id);
                    self.session_id = None;
                    self.turn_stop_reported = false;
                    self.observed_turn_active = false;
                    self.text_message_id = None;
                    self.text_attempt.clear();
                    return vec![ServerFrame::reply(api_id, ApiEvent::Ok)];
                }
                // Subscribe and controls also emit `done`. Exclude their ids,
                // but retain session-scoped completions fanned out by another
                // attachment or a server-initiated turn (whose id is zero).
                let completed_message = self.pending_message_id == Some(id);
                let completed_idle_interrupt = self.pending_soft_interrupt_ids.contains(&id);
                let control_done = self.pending_control_done_ids.remove(&id);
                let observed_done =
                    self.observed_turn_active && !control_done && self.session_id.is_some();
                if completed_message || completed_idle_interrupt || observed_done {
                    self.observed_turn_active = false;
                    self.turn_stop_reported = false;
                    self.activity_version += 1;
                    self.pending_message_id = None;
                    // Any other retained soft interrupts were queued into the
                    // turn which just ended. Their ids will not emit `done`.
                    self.pending_soft_interrupt_ids.clear();
                    let mut frames = self.finish_text();
                    self.text_attempt.clear();
                    frames.push(ServerFrame::event(ApiEvent::TurnDone {
                        session_id: session(self),
                        pending_soft_interrupts: self.pending_soft_interrupts_at_done.take(),
                    }));
                    frames
                } else {
                    vec![]
                }
            }
            "turn_stopped" | "provider_guardrail" => {
                if self.session_id.is_none() || self.turn_stop_reported {
                    return vec![];
                }
                self.turn_stop_reported = true;
                self.observed_turn_active = true;
                let reason = if kind == "provider_guardrail" {
                    jcode_harness_api::TurnStopReason::ProviderGuardrail
                } else {
                    serde_json::from_value(event["reason"].clone())
                        .unwrap_or(jcode_harness_api::TurnStopReason::Unknown)
                };
                vec![ServerFrame::event(ApiEvent::TurnStopped {
                    session_id: session(self),
                    reason,
                    message: event["message"]
                        .as_str()
                        .unwrap_or("The turn stopped unexpectedly.")
                        .to_string(),
                    provider_stop_reason: event["provider_stop_reason"]
                        .as_str()
                        .or_else(|| event["stop_reason"].as_str())
                        .map(str::to_string),
                })]
            }
            "interrupted" => {
                self.activity_version += 1;
                let mut frames = vec![];
                // Older runtimes may only emit Interrupted. An idle cancel is
                // not an abnormal turn, and a late notice after Done is not a
                // second stop. Keep observed activity until Done for observers.
                if !self.turn_stop_reported
                    && (self.observed_turn_active || self.pending_message_id.is_some())
                {
                    self.turn_stop_reported = true;
                    frames.push(ServerFrame::event(ApiEvent::TurnStopped {
                        session_id: session(self),
                        reason: jcode_harness_api::TurnStopReason::Interrupted,
                        message: "The turn was interrupted by a cancellation request.".into(),
                        provider_stop_reason: None,
                    }));
                }
                frames.push(ServerFrame::event(ApiEvent::SessionStatus {
                    session_id: session(self),
                    status: "cancelled".into(),
                    pending_soft_interrupts: None,
                }));
                frames
            }
            "wake_requested" => vec![ServerFrame::event(ApiEvent::WakeRequested {
                session_id: event["session_id"]
                    .as_str()
                    .map(str::to_string)
                    .unwrap_or_else(|| session(self)),
                reason: event["reason"].as_str().unwrap_or("").to_string(),
                notification: event["notification"].as_str().unwrap_or("").to_string(),
                wake_id: if self.wake_ack {
                    Some(self.wake_track(event["notification"].as_str().unwrap_or("")))
                } else {
                    None
                },
            })],
            "context_message_added" => {
                let id = event["id"].as_u64().unwrap_or(0);
                if self
                    .pending_no_reply_message_id
                    .is_some_and(|(legacy_id, _)| legacy_id == id)
                {
                    let (_, api_id) = self.pending_no_reply_message_id.take().unwrap();
                    vec![ServerFrame::reply(api_id, ApiEvent::Ok)]
                } else {
                    vec![]
                }
            }
            "split_response" => {
                let id = event["id"].as_u64().unwrap_or(0);
                let Some((_, api_id)) = self
                    .pending_fork_id
                    .take()
                    .filter(|(legacy_id, _)| *legacy_id == id)
                else {
                    return vec![];
                };
                let session_id = event["new_session_id"]
                    .as_str()
                    .unwrap_or_default()
                    .to_string();
                let metadata = Self::resolve_session_metadata(&session_id);
                vec![ServerFrame::reply(
                    api_id,
                    ApiEvent::SessionForked {
                        session: SessionInfo {
                            user_connected: self.user_connected_sessions.contains(&session_id),
                            edit_stats: None,
                            parent_session_id: None,
                            agent_label: None,
                            swarm_status: None,
                            transcript_bytes: Self::transcript_bytes(&session_id),
                            saved: metadata.as_ref().is_some_and(|value| value.saved),
                            updated_at_ms: Self::session_modified_ms(&session_id)
                                .map(|value| value as i64),
                            last_active_at_ms: metadata
                                .as_ref()
                                .and_then(|value| value.last_active_at_ms),
                            session_id,
                            working_dir: metadata
                                .as_ref()
                                .and_then(|value| value.working_dir.clone()),
                            title: event["new_session_name"]
                                .as_str()
                                .map(str::to_string)
                                .or_else(|| {
                                    metadata
                                        .as_ref()
                                        .and_then(PersistedSessionMetadata::display_title)
                                }),
                            status: "idle".into(),
                            archived: false,
                            archived_at_ms: None,
                            save_label: metadata
                                .as_ref()
                                .and_then(PersistedSessionMetadata::save_label),
                        },
                    },
                )]
            }
            "pong" => self
                .take_simple(event["id"].as_u64().unwrap_or(0), SimpleKind::Ping)
                .map(|api_id| vec![ServerFrame::reply(api_id, ApiEvent::Pong)])
                .unwrap_or_default(),
            "history" => {
                let id = event["id"].as_u64().unwrap_or(0);
                // The daemon volunteers the full session set on `history`,
                // which is the only place it appears: remember it so
                // `list_sessions` can answer with more than this connection.
                self.note_sessions(event);
                if let Some(api_id) = self.take_simple(id, SimpleKind::OkOnHistory) {
                    return vec![ServerFrame::reply(api_id, ApiEvent::Ok)];
                }
                if self
                    .pending_recovery_history
                    .as_ref()
                    .is_some_and(|(subscribe_id, target)| {
                        *subscribe_id == id
                            && event["session_id"].as_str().is_some_and(|sid| {
                                !sid.is_empty()
                                    && target.as_deref().is_none_or(|target| target == sid)
                            })
                    })
                {
                    self.pending_recovery_history = None;
                    let mut frames: Vec<_> = Self::attachment_recovery(event).into_iter().collect();
                    frames.extend(Self::side_panel_frame(
                        event["session_id"].as_str().unwrap_or(""),
                        &event["side_panel"],
                    ));
                    frames.extend(Self::applet_frame(
                        event["session_id"].as_str().unwrap_or(""),
                        &event["applets"],
                    ));
                    return frames;
                }
                // The catalog probe rides the same `history` reply shape but
                // carries no messages: it is model identity, not transcript.
                if self.pending_model_probe == Some(id) {
                    self.pending_model_probe = None;
                    self.note_models(event);
                    return vec![
                        ServerFrame::event(self.model_info(session(self), event)),
                        ServerFrame::event(self.runtime_info()),
                    ];
                }
                // A `list_models` that arrived before the catalog did: the
                // client asked too early, so answer it now that it is here.
                if let Some(api_id) = self.take_simple(id, SimpleKind::Models) {
                    self.note_models(event);
                    return vec![ServerFrame::reply(
                        api_id,
                        ApiEvent::Models {
                            session_id: session(self),
                            models: self.available_models.clone(),
                            current: self.current_model.clone(),
                        },
                    )];
                }
                if let Some(api_id) = self.take_simple(id, SimpleKind::RuntimeInfo) {
                    self.note_models(event);
                    return vec![ServerFrame::reply(api_id, self.runtime_info())];
                }
                let Some(api_id) = self.take_simple(id, SimpleKind::History) else {
                    return vec![];
                };
                let mut messages: Vec<HistoryMessage> = event["messages"]
                    .as_array()
                    .map(|messages| {
                        messages
                            .iter()
                            .map(|m| HistoryMessage {
                                response_stats: serde_json::from_value(m["response_stats"].clone())
                                    .unwrap_or(None),
                                role: m["role"].as_str().unwrap_or("").to_string(),
                                content: m["content"].as_str().unwrap_or("").to_string(),
                                tool: Self::history_tool(m),
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                // A stored terminal-looking row can still belong to a running
                // turn (e.g. an automatic continuation). Do not show a footer yet.
                if history_activity == Some(true) {
                    let start = messages.iter().rposition(|m| m.role == "user").unwrap_or(0);
                    for message in &mut messages[start..] {
                        message.response_stats = None;
                    }
                }
                let images = serde_json::from_value(event["images"].clone()).unwrap_or_default();
                let mut frames = vec![ServerFrame::reply(
                    api_id,
                    ApiEvent::History {
                        session_id: session(self),
                        messages,
                        images,
                    },
                )];
                // A snapshot requested before newer stream/terminal events must
                // not resurrect a completed turn or stop a newly started one.
                let fresh_activity =
                    self.pending_activity_snapshots.remove(&id) == Some(self.activity_version);
                if fresh_activity && let Some(active) = history_activity {
                    self.observed_turn_active = active;
                    frames.push(ServerFrame::event(ApiEvent::SessionStatus {
                        session_id: session(self),
                        status: if active { "running" } else { "idle" }.into(),
                        pending_soft_interrupts: None,
                    }));
                }
                // Correlation establishes ownership, but reject a conflicting
                // explicit session id rather than hydrating the wrong panel.
                if event["session_id"]
                    .as_str()
                    .is_none_or(|sid| Some(sid) == self.session_id.as_deref())
                {
                    frames.extend(Self::side_panel_frame(&session(self), &event["side_panel"]));
                    frames.extend(Self::applet_frame(&session(self), &event["applets"]));
                }
                frames
            }
            // The model can change mid-session (`/model`, a cycle, or an auth
            // change re-resolving the route), so both pushes are forwarded.
            "context_cap_changed" => {
                let id = event["id"].as_u64().unwrap_or(0);
                let reply_to = self.take_simple(id, SimpleKind::ContextCap);
                let changed = ApiEvent::ContextCapChanged {
                    session_id: event["session_id"]
                        .as_str()
                        .map(str::to_string)
                        .unwrap_or_else(|| session(self)),
                    max_context_tokens: event["max_context_tokens"]
                        .as_u64()
                        .and_then(|n| usize::try_from(n).ok())
                        .filter(|n| *n != 0),
                    effective_budget: event["effective_budget"]
                        .as_u64()
                        .and_then(|n| usize::try_from(n).ok())
                        .unwrap_or(0),
                };
                let mut frames = vec![ServerFrame::event(changed.clone())];
                if let Some(api_id) = reply_to {
                    frames.push(ServerFrame::reply(api_id, changed));
                }
                frames
            }
            // The daemon's applied model and effort (sent after every applied switch and on
            // attach). Mirrors the state into the cache and broadcasts it as identity, so the
            // hub stores what jcode runs, not what was asked for.
            "settings_state" => {
                if let Some(provider) = event["provider"].as_str() {
                    self.note_provider(provider);
                }
                if let Some(model) = event["model"].as_str() {
                    self.current_model = Some(model.to_string());
                }
                if event.get("effort").is_some() {
                    self.current_effort = event["effort"].as_str().map(str::to_string);
                }
                vec![ServerFrame::event(ApiEvent::ModelInfo {
                    session_id: session(self),
                    provider: self.current_provider.clone(),
                    model: self.current_model.clone(),
                    reasoning_effort: self.current_effort.clone(),
                    auth_method: self.current_credential.clone(),
                    account_label: self.current_account.clone(),
                })]
            }
            "model_changed" => {
                let id = event["id"].as_u64().unwrap_or(0);
                let reply_to = self.take_simple(id, SimpleKind::Model);
                // The daemon reports a rejected switch in-band, as an `error`
                // field on the success event rather than as an error frame.
                // Relayed as a real error so a client sees a failed request
                // instead of a silent no-op that leaves the picker wrong.
                if let Some(error) = event["error"].as_str() {
                    let frame = ApiEvent::Error {
                        code: ErrorCode::InvalidRequest,
                        message: error.to_string(),
                    };
                    return match reply_to {
                        Some(api_id) => vec![ServerFrame::reply(api_id, frame)],
                        None => vec![],
                    };
                }
                if let Some(model) = event["model"].as_str() {
                    self.current_model = Some(model.to_string());
                }
                if let Some(provider) = event["provider_name"].as_str() {
                    self.note_provider(provider);
                }
                self.note_credential(event);
                // Newer daemons report the effort the switched-to model runs
                // with (`null` when the switch cleared it). Older ones omit
                // the key, so the cached value is kept as before.
                if event.get("reasoning_effort").is_some() {
                    self.current_effort = event["reasoning_effort"].as_str().map(str::to_string);
                }
                let info = ApiEvent::ModelInfo {
                    session_id: session(self),
                    provider: self.current_provider.clone(),
                    model: self.current_model.clone(),
                    reasoning_effort: self.current_effort.clone(),
                    auth_method: self.current_credential.clone(),
                    account_label: self.current_account.clone(),
                };
                // Both a reply and a broadcast: the caller needs its request
                // resolved, and every other client watching the session needs
                // to know the model moved under them.
                match reply_to {
                    Some(api_id) => vec![
                        ServerFrame::reply(api_id, ApiEvent::Ok),
                        ServerFrame::event(info),
                    ],
                    None => vec![ServerFrame::event(info)],
                }
            }
            "reasoning_effort_changed" => {
                let id = event["id"].as_u64().unwrap_or(0);
                // Remember the new effort even when the change was requested by
                // another client, so later identity events stay truthful.
                // A success without `effort` means the provider now runs with
                // none (e.g. `none` normalised away), which is also a change.
                let changed = event["error"].as_str().is_none() && {
                    let effort = event["effort"].as_str().map(str::to_string);
                    let moved = self.current_effort != effort;
                    self.current_effort = effort;
                    moved
                };
                // A successful change is also broadcast as identity, mirroring
                // model_changed: every attached client needs to know the
                // effort moved under it, not only the one that asked.
                let info = changed.then(|| {
                    ServerFrame::event(ApiEvent::ModelInfo {
                        session_id: session(self),
                        provider: self.current_provider.clone(),
                        model: self.current_model.clone(),
                        reasoning_effort: self.current_effort.clone(),
                        auth_method: self.current_credential.clone(),
                        account_label: self.current_account.clone(),
                    })
                });
                let Some(api_id) = self.take_simple(id, SimpleKind::ReasoningEffort) else {
                    return info.into_iter().collect();
                };
                match event["error"].as_str() {
                    Some(error) => vec![ServerFrame::reply(
                        api_id,
                        ApiEvent::Error {
                            code: ErrorCode::InvalidRequest,
                            message: error.to_string(),
                        },
                    )],
                    None => std::iter::once(ServerFrame::reply(api_id, ApiEvent::Ok))
                        .chain(info)
                        .collect(),
                }
            }
            // Compaction is scheduled, not performed inline, and the daemon
            // reports refusal via `success: false` with a reason rather than
            // an error frame. Relayed as a real error so a client is not told
            // "done" about work that never happened.
            "compact_result" => {
                let id = event["id"].as_u64().unwrap_or(0);
                let Some(api_id) = self.take_simple(id, SimpleKind::Compact) else {
                    return vec![];
                };
                let message = event["message"].as_str().unwrap_or("").to_string();
                if event["success"].as_bool() == Some(false) {
                    return vec![ServerFrame::reply(
                        api_id,
                        ApiEvent::Error {
                            code: ErrorCode::InvalidRequest,
                            message,
                        },
                    )];
                }
                vec![ServerFrame::reply(
                    api_id,
                    ApiEvent::Compacted {
                        session_id: session(self),
                        message,
                    },
                )]
            }
            "session_renamed" => {
                let session_id = event["session_id"]
                    .as_str()
                    .map(str::to_string)
                    .unwrap_or_else(|| session(self));
                vec![ServerFrame::event(ApiEvent::SessionRenamed {
                    session_id,
                    title: event["title"].as_str().map(str::to_string),
                    display_title: event["display_title"].as_str().unwrap_or("").to_string(),
                })]
            }
            "model_usage_updated" => {
                let route = &event["route"];
                let (Some(model), Some(provider), Some(api_method), Ok(usage)) = (
                    route["model"].as_str(),
                    route["provider"].as_str(),
                    route["api_method"].as_str(),
                    serde_json::from_value::<jcode_harness_api::ModelUsage>(route["usage"].clone()),
                ) else {
                    return vec![];
                };
                let observed = self
                    .model_usage_updates
                    .entry((model.into(), provider.into(), api_method.into()))
                    .or_default();
                observed.merge_observation(&usage);
                for cached in &mut self.available_routes {
                    if model == cached.model
                        && provider == cached.provider
                        && api_method == cached.api_method
                    {
                        cached
                            .usage
                            .get_or_insert_with(Default::default)
                            .merge_observation(observed);
                    }
                }
                vec![ServerFrame::event(self.runtime_info())]
            }
            "available_models_updated" => {
                self.note_models(event);
                vec![
                    ServerFrame::event(self.model_info(session(self), event)),
                    ServerFrame::event(self.runtime_info()),
                ]
            }
            // Background-task traffic reaches clients as a notification whose
            // body is the markdown the TUI renders. The API refuses to make
            // clients re-derive a progress bar from prose, so the two shapes
            // that matter (a progress tick and a task finishing) are parsed
            // into one typed event and everything else is dropped.
            "notification" => {
                let message = event["message"].as_str().unwrap_or("");
                match parse_background_notification(message) {
                    Some(mut progress) => {
                        progress.session_id = session(self);
                        vec![ServerFrame::event(progress.into_event())]
                    }
                    None => vec![],
                }
            }
            "ack" => {
                let id = event["id"].as_u64().unwrap_or(0);
                // The daemon acking the in-flight `message` is the proof the
                // agent has the text: report it as its own event so a client
                // can move a message from "sent" to "acknowledged" without
                // waiting for the first token of the reply.
                if self.pending_message_id == Some(id) {
                    // Acceptance starts a turn before any provider output. An
                    // older idle snapshot must not stop this pre-stream turn.
                    self.observed_turn_active = true;
                    self.activity_version += 1;
                    return vec![ServerFrame::event(ApiEvent::MessageAccepted {
                        session_id: session(self),
                        client_msg_id: None,
                        disposition: None,
                        duplicate: None,
                    })];
                }
                let Some(index) = self
                    .pending_simple
                    .iter()
                    .position(|(legacy_id, _, _)| *legacy_id == id)
                else {
                    return vec![];
                };
                let (_, api_id, kind) = self.pending_simple.remove(index);
                match kind {
                    SimpleKind::Ok | SimpleKind::ToolControl => {
                        vec![ServerFrame::reply(api_id, ApiEvent::Ok)]
                    }
                    SimpleKind::ToolResultAck { call_id } => vec![
                        ServerFrame::reply(api_id, ApiEvent::Ok),
                        ServerFrame::event(ApiEvent::ToolResultAck { call_id }),
                    ],
                    SimpleKind::Credential {
                        provider,
                        configured,
                    } => vec![ServerFrame::reply(
                        api_id,
                        ApiEvent::CredentialUpdated {
                            provider,
                            configured,
                        },
                    )],
                    // Acks are not terminal replies for richer request kinds.
                    other => {
                        self.pending_simple.push((id, api_id, other));
                        vec![]
                    }
                }
            }
            "error" => {
                let id = event["id"].as_u64().unwrap_or(0);
                if let Some(reply) = self.control_error_reply(id, event) {
                    return vec![reply];
                }
                self.activity_version += 1;
                self.observed_turn_active = false;
                let id = event["id"].as_u64().unwrap_or(0);
                self.pending_control_done_ids.remove(&id);
                self.pending_activity_snapshots.remove(&id);
                if let Some((state_id, api_id, target)) = self.pending_attach_id.as_ref()
                    && (self.pending_attach_subscribe_id == Some(id) || *state_id == id)
                {
                    let api_id = *api_id;
                    let code = if target.is_some() {
                        ErrorCode::UnknownSession
                    } else {
                        ErrorCode::Internal
                    };
                    self.pending_attach_id = None;
                    self.pending_attach_subscribe_id = None;
                    self.pending_model_probe = None;
                    self.pending_recovery_history = None;
                    return vec![ServerFrame::reply(
                        api_id,
                        ApiEvent::Error {
                            code,
                            message: event["message"].as_str().unwrap_or("").to_string(),
                        },
                    )];
                }
                self.pending_soft_interrupt_ids
                    .retain(|pending_id| *pending_id != id);
                let message = event["message"].as_str().unwrap_or("").to_string();
                // A turn that fails ends with `error` *instead of* `done`, so
                // the turn is over: forget the pending message, or a later
                // unrelated `done` carrying the same id would be reported as
                // this turn finishing.
                if self.pending_message_id == Some(id) {
                    self.pending_message_id = None;
                }
                let no_reply_api_id = self
                    .pending_no_reply_message_id
                    .filter(|(legacy_id, _)| *legacy_id == id)
                    .map(|(_, api_id)| api_id);
                if no_reply_api_id.is_some() {
                    self.pending_no_reply_message_id = None;
                }
                let fork_api_id = self
                    .pending_fork_id
                    .filter(|(legacy_id, _)| *legacy_id == id)
                    .map(|(_, api_id)| api_id);
                if fork_api_id.is_some() {
                    self.pending_fork_id = None;
                }
                // Route to a pending request when possible, else stream it.
                let reply_to = no_reply_api_id.or(fork_api_id).or_else(|| {
                    self.pending_simple
                        .iter()
                        .position(|(legacy_id, _, _)| *legacy_id == id)
                        .map(|index| self.pending_simple.remove(index).1)
                });
                let frame_event = ApiEvent::Error {
                    code: ErrorCode::Internal,
                    message,
                };
                let mut frames = vec![match reply_to {
                    Some(api_id) => ServerFrame::reply(api_id, frame_event),
                    None => ServerFrame::event(frame_event),
                }];
                if reply_to.is_none() && self.turn_stop_reported {
                    self.turn_stop_reported = false;
                    self.pending_message_id = None;
                    self.pending_soft_interrupt_ids.clear();
                    frames.extend(self.finish_text());
                    self.text_attempt.clear();
                    frames.push(ServerFrame::event(ApiEvent::TurnDone {
                        session_id: session(self),
                        pending_soft_interrupts: self.pending_soft_interrupts_at_done.take(),
                    }));
                }
                frames
            }
            "soft_interrupt_injected" => {
                // Daemon-originated injections (background task results,
                // system notes) are also turn boundaries an embedder may care
                // about, so forward every injection, not only id-bearing ones.
                let client_ids = event["client_ids"]
                    .as_array()
                    .map(|ids| {
                        ids.iter()
                            .filter_map(|id| id.as_str().map(str::to_string))
                            .collect()
                    })
                    .unwrap_or_default();
                // Injection precedes the response that sees it: whatever text
                // was open belongs to the previous response.
                let mut frames = self.finish_text();
                self.observed_turn_active = true;
                self.activity_version += 1;
                frames.push(ServerFrame::event(ApiEvent::SoftInterruptInjected {
                    session_id: session(self),
                    client_ids,
                    point: event["point"].as_str().unwrap_or("").to_string(),
                    tools_skipped: event["tools_skipped"].as_u64().map(|n| n as u32),
                    display_role: event["display_role"].as_str().map(str::to_string),
                }));
                frames
            }
            "soft_interrupt_queue" => {
                let pending = event["pending"].as_u64().unwrap_or(0) as u32;
                self.pending_soft_interrupts_at_done = (pending > 0).then_some(pending);
                vec![]
            }
            "soft_interrupts_cancelled" => {
                let id = event["id"].as_u64().unwrap_or(0);
                let Some(api_id) = self.take_simple(id, SimpleKind::SoftInterruptCancel) else {
                    return vec![];
                };
                let strings = |key: &str| -> Vec<String> {
                    event[key]
                        .as_array()
                        .map(|ids| {
                            ids.iter()
                                .filter_map(|id| id.as_str().map(str::to_string))
                                .collect()
                        })
                        .unwrap_or_default()
                };
                vec![ServerFrame::reply(
                    api_id,
                    ApiEvent::SoftInterruptsCancelled {
                        cancelled: strings("cancelled"),
                        not_queued: strings("not_queued"),
                    },
                )]
            }
            "background_tool_result" => {
                let id = event["id"].as_u64().unwrap_or(0);
                let Some(api_id) = self.take_simple(id, SimpleKind::BackgroundTool) else {
                    return vec![];
                };
                vec![ServerFrame::reply(
                    api_id,
                    ApiEvent::BackgroundToolResult {
                        moved: event["moved"].as_bool().unwrap_or(false),
                        tool_call_id: event["tool_call_id"].as_str().map(str::to_string),
                        tool_name: event["tool_name"].as_str().map(str::to_string),
                    },
                )]
            }
            // Everything else on the legacy stream is not part of the stable
            // API surface yet; drop it.
            _ => vec![],
        };
        for frame in &mut frames {
            if let ApiEvent::Attached { session } | ApiEvent::SessionForked { session } =
                &mut frame.event
            {
                jcode_harness_api::enrich_sessions_from_local_edit_stats(std::slice::from_mut(
                    session,
                ));
                jcode_harness_api::enrich_sessions_from_local_swarm_state(std::slice::from_mut(
                    session,
                ));
            }
        }
        frames
    }
}
