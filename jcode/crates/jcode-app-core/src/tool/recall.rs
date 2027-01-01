//! `recall`: budgeted access to the original transcript, session search, and fold state.
//!
//! Everything in this module is pure: the caller passes a [`RecallView`] built
//! from in-memory manager state, and these functions never touch disk or load a
//! session. The public entry points are [`execute`] plus the per-action helpers
//! ([`read_action`], [`search_action`], [`status_action`]) so a `Tool` wrapper can
//! be added by the registration layer without duplicating logic.

use jcode_compaction_core::folding::{ContextFold, FoldCandidate, message_ref, parse_ref};
use jcode_message_types::{ContentBlock, Message, Role};
use serde_json::{Map, Value, json};

use crate::compaction::{CHARS_PER_TOKEN, ContextSnapshot, message_char_count};

/// Hard ceiling for one `read` response, in bytes.
pub const RECALL_OUTPUT_BYTES: usize = 50_000;
/// Default `read` budget, in tokens.
pub const READ_BUDGET_DEFAULT: usize = 4_000;
/// Maximum `read` budget, in tokens.
pub const READ_BUDGET_MAX: usize = 12_000;
/// Default `search` hits per page.
pub const SEARCH_LIMIT_DEFAULT: usize = 10;
/// Maximum `search` hits per page.
pub const SEARCH_LIMIT_MAX: usize = 50;
/// Characters of context around a search match in a hit snippet.
pub const SNIPPET_CHARS: usize = 300;
/// BM25 term-frequency saturation.
pub const BM25_K1: f64 = 1.2;
/// BM25 length-normalization strength.
pub const BM25_B: f64 = 0.75;
/// Hits scoring below this fraction of the top score are dropped.
pub const RELATIVE_FLOOR: f64 = 0.2;

/// Tool description for the model. First sentence is 11 tokens.
pub const DESCRIPTION: &str = "\
Recall original transcript messages, search the session, or inspect fold state. \
Actions: read (default when refs or turns are given) returns originals verbatim within a token budget; \
search (query) ranks content blocks; status (no args) returns the context meter, folds tree, pins, candidates and boundary. \
Refs: mNNNNN is 1-based, ranges are inclusive (m00040..m00092), f12 reads a fold's source messages, sess_<id>:mNNNNN is parsed only. \
[context-ref: mNNNNN] tags printed in the transcript jump straight to recall(read, refs=[\"m00040\"]). \
read: budget_tokens default 4000, max 12000; output ceiling 50000 bytes; paging via cursor/next_cursor; clipped blocks say content_incomplete and n_chars, and a fold summary is never substituted for an original. \
search: BM25-lite OR ranking over content blocks including tool args and reasoning; limit default 10, max 50; scope=current (past/all not wired yet, needs session_search), region=all|folded|active, role=user|assistant; regex is safe-checked and falls back to keywords. \
Prefer read when you know the ref; search first, then read the winning ref verbatim. \
Legacy conversation_search fields (query, turns{start,end} zero-based end-exclusive, stats=true, limit, role, context_before/after, include_tools, include_current, include_system, source, max_per_session) are accepted; unused or unknown fields are echoed under ignored. \
Inside ipython, recall(...) returns the same result as a Python dict/str, so you can read a large range and print only the lines you need.";

/// One parsed reference from a `refs` argument.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RefItem {
    /// Single 0-based transcript index (rendered as 1-based `mNNNNN`).
    Message(usize),
    /// Inclusive index range.
    Range(usize, usize),
    /// Fold id, rendered `f12`.
    Fold(u64),
    /// Inclusive fold id range, rendered `f12..f18`.
    FoldRange(u64, u64),
    /// Cross-session ref, parsed only; execution is a seam to the past scope.
    CrossSession { session: String, message: usize },
}

impl RefItem {
    #[allow(dead_code)]
    pub fn is_cross_session(&self) -> bool {
        matches!(self, Self::CrossSession { .. })
    }

    /// Canonical rendering through the shared `message_ref` renderer.
    pub fn render(&self) -> String {
        match self {
            Self::Message(idx) => message_ref(*idx),
            Self::Range(start, end) => format!("{}..{}", message_ref(*start), message_ref(*end)),
            Self::Fold(id) => format!("f{id}"),
            Self::FoldRange(start, end) => format!("f{start}..f{end}"),
            Self::CrossSession { session, message } => {
                format!("sess_{session}:{}", message_ref(*message))
            }
        }
    }
}

/// Action selected by the input (explicitly or by inference).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecallAction {
    Status,
    Search,
    Read,
}

impl RecallAction {
    #[allow(dead_code)]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Status => "status",
            Self::Search => "search",
            Self::Read => "read",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "status" | "stats" => Some(Self::Status),
            "search" => Some(Self::Search),
            "read" => Some(Self::Read),
            _ => None,
        }
    }
}

/// Tolerant, validated form of a raw `recall` input.
#[derive(Debug, Clone)]
pub struct ParsedRecallInput {
    pub action: RecallAction,
    pub action_explicit: bool,
    pub query: Option<String>,
    pub regex: bool,
    pub scope: String,
    pub region: String,
    pub role: Option<String>,
    pub refs: Vec<RefItem>,
    /// Legacy zero-based, end-exclusive window.
    pub turns: Option<(usize, usize)>,
    pub budget_tokens: usize,
    pub budget_tokens_explicit: bool,
    pub cursor: Option<String>,
    pub limit: usize,
    pub limit_explicit: bool,
    /// Legacy `conversation_search` switch; false skips tool blocks in search.
    pub include_tools: bool,
    /// Fields the chosen action did not consume, echoed so nothing is dropped.
    pub ignored: Map<String, Value>,
}

/// Boundary numbers reported by `status` and in ref-error hints.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RecallBoundary {
    pub keep_messages: usize,
    pub keep_tail_tokens: usize,
    pub compacted_count: usize,
    /// 0-based index of the first foldable message.
    pub first_foldable: usize,
}

/// Pure read-only view of the session state `recall` operates on.
#[derive(Debug, Clone)]
pub struct RecallView<'a> {
    pub messages: &'a [Message],
    pub folds: &'a [ContextFold],
    pub compacted_count: usize,
    pub pins: &'a [(usize, usize)],
    pub snapshot: Option<&'a ContextSnapshot>,
    pub boundary: RecallBoundary,
    pub candidates: &'a [FoldCandidate],
    /// Caller-supplied session turn count; 0 derives from user-role messages.
    pub turns: usize,
}

impl<'a> RecallView<'a> {
    pub fn new(messages: &'a [Message], folds: &'a [ContextFold]) -> Self {
        Self {
            messages,
            folds,
            compacted_count: 0,
            pins: &[],
            snapshot: None,
            boundary: RecallBoundary::default(),
            candidates: &[],
            turns: 0,
        }
    }

    pub fn compacted(mut self, compacted_count: usize) -> Self {
        self.compacted_count = compacted_count;
        self.boundary.compacted_count = compacted_count;
        self
    }

    pub fn with_pins(mut self, pins: &'a [(usize, usize)]) -> Self {
        self.pins = pins;
        self
    }

    pub fn with_snapshot(mut self, snapshot: &'a ContextSnapshot) -> Self {
        self.snapshot = Some(snapshot);
        self
    }

    pub fn with_boundary(mut self, boundary: RecallBoundary) -> Self {
        self.boundary = boundary;
        self
    }

    pub fn with_candidates(mut self, candidates: &'a [FoldCandidate]) -> Self {
        self.candidates = candidates;
        self
    }

    pub fn with_turns(mut self, turns: usize) -> Self {
        self.turns = turns;
        self
    }
}

/// Parse one ref token: `mNNNNN`, inclusive `mNNNNN..mNNNNN`, `f12`, `f12..f18`,
/// or `sess_<id>:mNNNNN` (parsed only).
pub fn parse_ref_token(token: &str) -> Result<RefItem, String> {
    let token = token.trim();
    if token.is_empty() {
        return Err("empty ref".to_string());
    }
    if let Some((left, right)) = token.split_once(':') {
        let Some(session) = left.strip_prefix("sess_") else {
            return Err(format!(
                "invalid ref \"{token}\": the only cross-session syntax is sess_<id>:mNNNNN"
            ));
        };
        if session.is_empty() {
            return Err(format!(
                "invalid ref \"{token}\": missing session id after sess_"
            ));
        }
        if right.contains("..") {
            return Err(format!(
                "invalid ref \"{token}\": cross-session ranges are not supported yet; pass one sess_<id>:mNNNNN ref"
            ));
        }
        let idx = parse_ref(right).map_err(|err| format!("invalid ref \"{token}\": {err}"))?;
        return Ok(RefItem::CrossSession {
            session: session.to_string(),
            message: idx,
        });
    }
    if let Some(rest) = token.strip_prefix('f') {
        if rest.chars().next().is_some_and(|c| c.is_ascii_digit()) {
            if let Some((a, b)) = rest.split_once("..") {
                let b = b.strip_prefix('=').unwrap_or(b);
                let a = a.strip_prefix('f').unwrap_or(a);
                let b = b.strip_prefix('f').unwrap_or(b);
                if a.is_empty() || b.is_empty() {
                    return Err(format!(
                        "invalid ref \"{token}\": expected f<N>..f<M>"
                    ));
                }
                let start = parse_fold_id(a, token)?;
                let end = parse_fold_id(b, token)?;
                if start > end {
                    return Err(format!(
                        "invalid ref \"{token}\": fold range is reversed (start must be <= end)"
                    ));
                }
                return Ok(RefItem::FoldRange(start, end));
            }
            return Ok(RefItem::Fold(parse_fold_id(rest, token)?));
        }
    }
    if let Some((a, b)) = token.split_once("..") {
        let b = b.strip_prefix('=').unwrap_or(b);
        if a.is_empty() || b.is_empty() {
            return Err(format!(
                "invalid ref \"{token}\": expected mNNNNN..mNNNNN"
            ));
        }
        if a.starts_with('f') || b.starts_with('f') || a.contains(':') || b.contains(':') {
            return Err(format!(
                "invalid ref \"{token}\": fold and cross-session ranges use one ref per string"
            ));
        }
        let start = parse_ref(a).map_err(|err| format!("invalid ref \"{token}\": {err}"))?;
        let end = parse_ref(b).map_err(|err| format!("invalid ref \"{token}\": {err}"))?;
        if start > end {
            return Err(format!(
                "invalid ref \"{token}\": range is reversed (mNNNNN ranges are inclusive and ascending)"
            ));
        }
        return Ok(RefItem::Range(start, end));
    }
    let idx = parse_ref(token).map_err(|err| {
        format!(
            "invalid ref \"{token}\": expected mNNNNN, mNNNNN..mNNNNN, f12, or sess_<id>:mNNNNN ({err})"
        )
    })?;
    Ok(RefItem::Message(idx))
}

fn parse_fold_id(s: &str, full: &str) -> Result<u64, String> {
    s.parse::<u64>()
        .map_err(|_| format!("invalid fold ref \"{full}\": expected f<number>"))
}

/// Parse a `refs` value: a single string (comma or whitespace separated) or an
/// array of strings. Missing/null/empty yields an empty list.
pub fn parse_refs(value: Option<&Value>) -> Result<Vec<RefItem>, String> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let mut out = Vec::new();
    match value {
        Value::Null => {}
        Value::String(s) => {
            for part in s.split(|c: char| c == ',' || c.is_whitespace()) {
                let part = part.trim();
                if part.is_empty() {
                    continue;
                }
                out.push(parse_ref_token(part)?);
            }
        }
        Value::Array(items) => {
            for item in items {
                match item {
                    Value::String(s) => {
                        for part in s.split(|c: char| c == ',' || c.is_whitespace()) {
                            let part = part.trim();
                            if part.is_empty() {
                                continue;
                            }
                            out.push(parse_ref_token(part)?);
                        }
                    }
                    Value::Null => {}
                    other => {
                        return Err(format!(
                            "refs entries must be strings like \"m00040\" or \"m00040..m00092\"; got {other}"
                        ));
                    }
                }
            }
        }
        other => {
            return Err(format!(
                "refs must be a string or an array of strings; got {other}"
            ));
        }
    }
    Ok(out)
}

fn infer_action(map: &Map<String, Value>) -> RecallAction {
    let stats = map
        .get("stats")
        .map(|v| match v {
            Value::Bool(b) => *b,
            Value::Null => false,
            _ => true,
        })
        .unwrap_or(false);
    if stats {
        return RecallAction::Status;
    }
    if let Some(q) = map.get("query") {
        let non_empty = !q.is_null() && !q.as_str().is_some_and(|s| s.trim().is_empty());
        if non_empty {
            return RecallAction::Search;
        }
    }
    let refs_present = match map.get("refs") {
        None | Some(Value::Null) => false,
        Some(Value::String(s)) => !s.trim().is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(_) => true,
    };
    let turns_present = map.get("turns").is_some_and(|v| !v.is_null());
    if refs_present || turns_present {
        RecallAction::Read
    } else {
        RecallAction::Status
    }
}

fn take_u64(map: &Map<String, Value>, key: &str) -> Result<Option<u64>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(n)) => n
            .as_u64()
            .map(Some)
            .ok_or_else(|| format!("`{key}` must be a non-negative integer; got {n}")),
        Some(Value::String(s)) => s
            .trim()
            .parse::<u64>()
            .map(Some)
            .map_err(|_| format!("`{key}` must be a non-negative integer; got \"{s}\"")),
        Some(other) => Err(format!(
            "`{key}` must be a non-negative integer; got {other}"
        )),
    }
}

fn take_bool(map: &Map<String, Value>, key: &str) -> Result<Option<bool>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(Value::String(s)) => match s.trim().to_ascii_lowercase().as_str() {
            "true" | "1" | "yes" => Ok(Some(true)),
            "false" | "0" | "no" => Ok(Some(false)),
            _ => Err(format!("`{key}` must be a boolean; got \"{s}\"")),
        },
        Some(other) => Err(format!("`{key}` must be a boolean; got {other}")),
    }
}

fn take_string(map: &Map<String, Value>, key: &str) -> Result<Option<String>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(other) => Err(format!("`{key}` must be a string; got {other}")),
    }
}

fn parse_turns(value: Option<&Value>) -> Result<Option<(usize, usize)>, String> {
    let Some(value) = value else {
        return Ok(None);
    };
    if value.is_null() {
        return Ok(None);
    }
    let Some(obj) = value.as_object() else {
        return Err(format!(
            "`turns` must be an object with start and end (legacy zero-based, end exclusive); got {value}"
        ));
    };
    let get = |key: &str| -> Result<usize, String> {
        match obj.get(key) {
            None | Some(Value::Null) => Err(format!(
                "`turns` requires both start and end (legacy zero-based, end exclusive)"
            )),
            Some(Value::Number(n)) => n
                .as_u64()
                .map(|v| v as usize)
                .ok_or_else(|| format!("`turns.{key}` must be a non-negative integer; got {n}")),
            Some(Value::String(s)) => s
                .trim()
                .parse::<usize>()
                .map_err(|_| format!("`turns.{key}` must be a non-negative integer; got \"{s}\"")),
            Some(other) => Err(format!(
                "`turns.{key}` must be a non-negative integer; got {other}"
            )),
        }
    };
    let start = get("start")?;
    let end = get("end")?;
    if end < start {
        return Err(format!(
            "`turns.end` ({end}) must be >= `turns.start` ({start}); turns are zero-based and end-exclusive"
        ));
    }
    Ok(Some((start, end)))
}

/// Parse and validate a raw `recall` input without touching any session state.
pub fn parse_input(input: &Value) -> Result<ParsedRecallInput, String> {
    let empty = Map::new();
    let map = match input {
        Value::Object(map) => map,
        Value::Null => &empty,
        other => return Err(format!("recall input must be a JSON object; got {other}")),
    };

    let explicit_raw = match map.get("action") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(other) => {
            return Err(format!(
                "`action` must be a string (status, search, or read); got {other}"
            ));
        }
    };
    let action_explicit = explicit_raw.is_some();
    let action = match explicit_raw.as_deref() {
        Some(raw) => RecallAction::parse(raw).ok_or_else(|| {
            format!("unknown action \"{raw}\"; expected status, search, or read")
        })?,
        None => infer_action(map),
    };

    // Which keys the selected action consumes; everything else is echoed.
    let mut consumed: Vec<&str> = vec!["action", "scope"];
    match action {
        RecallAction::Status => consumed.push("stats"),
        RecallAction::Search => consumed.extend([
            "query",
            "regex",
            "region",
            "role",
            "limit",
            "cursor",
            "include_tools",
        ]),
        RecallAction::Read => consumed.extend(["refs", "turns", "budget_tokens", "cursor"]),
    }

    let scope = take_string(map, "scope")?
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "current".to_string());
    if !matches!(scope.as_str(), "current" | "past" | "all") {
        return Err(format!(
            "`scope` must be current, past, or all; got \"{scope}\""
        ));
    }

    let mut parsed = ParsedRecallInput {
        action,
        action_explicit,
        query: None,
        regex: false,
        scope,
        region: "all".to_string(),
        role: None,
        refs: Vec::new(),
        turns: None,
        budget_tokens: READ_BUDGET_DEFAULT,
        budget_tokens_explicit: false,
        cursor: None,
        limit: SEARCH_LIMIT_DEFAULT,
        limit_explicit: false,
        include_tools: true,
        ignored: Map::new(),
    };

    match action {
        RecallAction::Status => {}
        RecallAction::Search => {
            parsed.query = take_string(map, "query")?;
            parsed.regex = take_bool(map, "regex")?.unwrap_or(false);
            parsed.region = take_string(map, "region")?
                .map(|s| s.trim().to_ascii_lowercase())
                .unwrap_or_else(|| "all".to_string());
            if !matches!(parsed.region.as_str(), "all" | "folded" | "active") {
                return Err(format!(
                    "`region` must be all, folded, or active; got \"{}\"",
                    parsed.region
                ));
            }
            parsed.role = take_string(map, "role")?
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty());
            if let Some(role) = &parsed.role {
                if !matches!(role.as_str(), "user" | "assistant") {
                    return Err(format!(
                        "`role` must be user or assistant; got \"{role}\""
                    ));
                }
            }
            if let Some(limit) = take_u64(map, "limit")? {
                parsed.limit_explicit = true;
                if limit == 0 {
                    return Err(format!(
                        "`limit` must be >= 1 (default {SEARCH_LIMIT_DEFAULT}, max {SEARCH_LIMIT_MAX})"
                    ));
                }
                parsed.limit = (limit as usize).min(SEARCH_LIMIT_MAX);
            }
            parsed.include_tools = take_bool(map, "include_tools")?.unwrap_or(true);
            parsed.cursor = take_string(map, "cursor")?;
        }
        RecallAction::Read => {
            parsed.refs = parse_refs(map.get("refs"))?;
            parsed.turns = parse_turns(map.get("turns"))?;
            if !parsed.refs.is_empty() && parsed.turns.is_some() {
                // refs win; keep legacy turns visible under ignored.
            } else if parsed.refs.is_empty() {
                if let Some((start, end)) = parsed.turns.take() {
                    if end > start {
                        parsed.refs = vec![RefItem::Range(start, end - 1)];
                    }
                    // Remember the legacy window so read can label it deprecated.
                    parsed.turns = Some((start, end));
                }
            }
            if let Some(budget) = take_u64(map, "budget_tokens")? {
                parsed.budget_tokens_explicit = true;
                if budget == 0 {
                    return Err(format!(
                        "`budget_tokens` must be > 0 (default {READ_BUDGET_DEFAULT}, max {READ_BUDGET_MAX})"
                    ));
                }
                parsed.budget_tokens = (budget as usize).min(READ_BUDGET_MAX);
            }
            parsed.cursor = take_string(map, "cursor")?;
        }
    }

    // Echo every field the chosen action did not consume.
    for (key, value) in map {
        if !consumed.contains(&key.as_str()) {
            parsed.ignored.insert(key.clone(), value.clone());
        } else if action == RecallAction::Read
            && key == "turns"
            && parsed.turns.is_none()
            && !map.get("refs").map(|v| v.is_null()).unwrap_or(true)
        {
            parsed.ignored.insert(key.clone(), value.clone());
        }
    }

    Ok(parsed)
}

// ---------------------------------------------------------------------------
// Shared formatting helpers
// ---------------------------------------------------------------------------

/// Human-friendly token budget label: 4000 -> `4k`, 12000 -> `12k`, 1500 -> `1.5k`.
fn fmt_budget(tokens: usize) -> String {
    if tokens % 1000 == 0 {
        format!("{}k", tokens / 1000)
    } else {
        format!("{:.1}k", tokens as f64 / 1000.0)
    }
}

fn role_str(role: &Role) -> &'static str {
    match role {
        Role::User => "user",
        Role::Assistant => "assistant",
    }
}

/// The one-line context meter printed at the top of every recall response.
pub fn context_header(view: &RecallView<'_>) -> String {
    let (observed, estimated, limit, folds, saved) = match view.snapshot {
        Some(snap) => (
            snap.observed_tokens
                .map(|v| v.to_string())
                .unwrap_or_else(|| "-".to_string()),
            snap.estimated_tokens.to_string(),
            snap.limit.to_string(),
            snap.active_folds.to_string(),
            snap.folded_chars_saved.to_string(),
        ),
        None => {
            let chars: usize = view.messages.iter().map(message_char_count).sum();
            let estimated = chars / CHARS_PER_TOKEN;
            let active = view.folds.iter().filter(|f| f.active).count();
            let saved: usize = view
                .folds
                .iter()
                .filter(|f| f.active)
                .map(|f| {
                    view.messages
                        .get(f.start..=f.end.min(view.messages.len().saturating_sub(1)))
                        .map(|slice| slice.iter().map(message_char_count).sum::<usize>())
                        .unwrap_or(0)
                        .saturating_sub(f.summary.len())
                })
                .sum();
            (
                "-".to_string(),
                estimated.to_string(),
                "-".to_string(),
                active.to_string(),
                saved.to_string(),
            )
        }
    };
    format!(
        "[context observed={observed} estimated={estimated} limit={limit} folds={folds} saved={saved}]"
    )
}

/// Kind label for a content block.
pub fn block_kind(block: &ContentBlock) -> &'static str {
    match block {
        ContentBlock::Text { .. } => "text",
        ContentBlock::Reasoning { .. }
        | ContentBlock::ReasoningTrace { .. }
        | ContentBlock::AnthropicThinking { .. }
        | ContentBlock::OpenAIReasoning { .. } => "reasoning",
        ContentBlock::ToolUse { .. } => "tool_use",
        ContentBlock::ToolResult { .. } => "tool_result",
        ContentBlock::Image { .. } => "image",
        ContentBlock::OpenAICompaction { .. } => "compaction",
        ContentBlock::ToolReference { .. } => "tool_reference",
        ContentBlock::ProviderNative { .. } => "provider_native",
    }
}

/// Plain-text rendering of one content block's payload.
pub fn block_text(block: &ContentBlock) -> String {
    match block {
        ContentBlock::Text { text, .. } => text.clone(),
        ContentBlock::Reasoning { text } | ContentBlock::ReasoningTrace { text } => text.clone(),
        ContentBlock::AnthropicThinking { thinking, .. } => thinking.clone(),
        ContentBlock::OpenAIReasoning { summary, .. } => {
            if summary.is_empty() {
                "[encrypted reasoning]".to_string()
            } else {
                summary.join("\n")
            }
        }
        ContentBlock::ToolUse { id, name, input, .. } => {
            format!("[tool_use {name} id={id}] {input}")
        }
        ContentBlock::ToolResult {
            tool_use_id,
            content,
            is_error,
        } => {
            let tag = if is_error.unwrap_or(false) {
                "tool_result error"
            } else {
                "tool_result"
            };
            format!("[{tag} id={tool_use_id}]\n{content}")
        }
        ContentBlock::Image { media_type, data } => {
            format!("[image {media_type} {} chars]", data.len())
        }
        ContentBlock::OpenAICompaction { encrypted_content } => {
            format!("[openai compaction {} chars]", encrypted_content.len())
        }
        ContentBlock::ToolReference {
            tool_use_id,
            tool_name,
        } => format!("[tool_reference {tool_name} id={tool_use_id}]"),
        ContentBlock::ProviderNative { provider, item } => {
            format!("[provider_native {provider}] {item}")
        }
    }
}

/// The active fold covering `idx`, falling back to any fold that covers it.
pub fn fold_covering(view: &RecallView<'_>, idx: usize) -> Option<u64> {
    view.folds
        .iter()
        .filter(|f| f.active && f.start <= idx && idx <= f.end)
        .max_by_key(|f| (f.start, f.id))
        .or_else(|| {
            view.folds
                .iter()
                .filter(|f| f.start <= idx && idx <= f.end)
                .max_by_key(|f| (f.start, f.id))
        })
        .map(|f| f.id)
}

fn ref_suffix(view: &RecallView<'_>, idx: usize) -> String {
    match fold_covering(view, idx) {
        Some(id) => format!("{} (inside fold f{id})", message_ref(idx)),
        None => message_ref(idx),
    }
}

/// Resolve a user-supplied cursor (`mNNNNN`) to a 0-based message index.
fn parse_cursor(cursor: &str) -> Result<usize, String> {
    parse_ref(cursor.trim())
        .map_err(|err| format!("invalid cursor \"{cursor}\": expected the next=mNNNNN ref ({err})"))
}

fn legal_bounds_note(view: &RecallView<'_>) -> String {
    let len = view.messages.len();
    let range = if len == 0 {
        "none".to_string()
    } else {
        format!("{}..{}", message_ref(0), message_ref(len - 1))
    };
    format!(
        "transcript has {} messages ({range}); boundary: compacted_count={}, keep_messages={}, keep_tail_tokens={}, first_foldable={}",
        len,
        view.boundary.compacted_count.max(view.compacted_count),
        view.boundary.keep_messages,
        view.boundary.keep_tail_tokens,
        if len == 0 {
            "-".to_string()
        } else {
            message_ref(view.boundary.first_foldable.min(len - 1))
        }
    )
}

fn nearest_refs(view: &RecallView<'_>, idx: usize) -> String {
    let len = view.messages.len();
    if len == 0 {
        return "none".to_string();
    }
    let clamped = idx.min(len - 1);
    let lo = clamped.saturating_sub(2);
    let hi = clamped.min(len - 1);
    (lo..=hi)
        .map(message_ref)
        .collect::<Vec<_>>()
        .join(", ")
}

/// Resolve `refs` into ordered, de-duplicated message indices plus a label.
fn resolve_refs(view: &RecallView<'_>, refs: &[RefItem]) -> Result<(Vec<usize>, String), String> {
    let len = view.messages.len();
    let mut indices: Vec<usize> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut labels: Vec<String> = Vec::new();
    let push = |idx: usize, indices: &mut Vec<usize>, seen: &mut std::collections::HashSet<usize>| {
        if seen.insert(idx) {
            indices.push(idx);
        }
    };
    for item in refs {
        match item {
            RefItem::Message(idx) => {
                if *idx >= len {
                    return Err(format!(
                        "ref {} does not exist: {}. Nearest legal refs: {}",
                        message_ref(*idx),
                        legal_bounds_note(view),
                        nearest_refs(view, *idx)
                    ));
                }
                labels.push(message_ref(*idx));
                push(*idx, &mut indices, &mut seen);
            }
            RefItem::Range(start, end) => {
                if *start >= len {
                    return Err(format!(
                        "ref {} does not exist: {}. Nearest legal refs: {}",
                        item.render(),
                        legal_bounds_note(view),
                        nearest_refs(view, *start)
                    ));
                }
                let hi = (*end).min(len - 1);
                labels.push(if hi == *end {
                    item.render()
                } else {
                    format!("{}..{}", message_ref(*start), message_ref(hi))
                });
                for idx in *start..=hi {
                    push(idx, &mut indices, &mut seen);
                }
            }
            RefItem::Fold(id) => {
                let fold = view.folds.iter().find(|f| f.id == *id).ok_or_else(|| {
                    let ids = view
                        .folds
                        .iter()
                        .map(|f| format!("f{}", f.id))
                        .collect::<Vec<_>>();
                    format!(
                        "fold f{id} does not exist; known folds: {}",
                        if ids.is_empty() {
                            "none".to_string()
                        } else {
                            ids.join(", ")
                        }
                    )
                })?;
                if fold.start >= len {
                    return Err(format!(
                        "fold f{id} starts past the end of the transcript: {}",
                        legal_bounds_note(view)
                    ));
                }
                let hi = fold.end.min(len - 1);
                labels.push(format!(
                    "f{id} -> {}..{}",
                    message_ref(fold.start),
                    message_ref(hi)
                ));
                for idx in fold.start..=hi {
                    push(idx, &mut indices, &mut seen);
                }
            }
            RefItem::FoldRange(start, end) => {
                let mut any = false;
                for id in *start..=*end {
                    if let Some(fold) = view.folds.iter().find(|f| f.id == id) {
                        any = true;
                        if fold.start < len {
                            let hi = fold.end.min(len - 1);
                            for idx in fold.start..=hi {
                                push(idx, &mut indices, &mut seen);
                            }
                        }
                    }
                }
                if !any {
                    return Err(format!(
                        "no folds exist in {}; known folds: {}",
                        item.render(),
                        if view.folds.is_empty() {
                            "none".to_string()
                        } else {
                            view.folds
                                .iter()
                                .map(|f| format!("f{}", f.id))
                                .collect::<Vec<_>>()
                                .join(", ")
                        }
                    ));
                }
                labels.push(item.render());
            }
            RefItem::CrossSession { session, message } => {
                return Err(format!(
                    "ref {} points at another session: cross-session reads are not wired into recall yet; use the session_search tool with source=\"{session}\" (include_current=false by default) for past sessions",
                    RefItem::CrossSession {
                        session: session.clone(),
                        message: *message
                    }
                    .render()
                ));
            }
        }
    }
    Ok((indices, labels.join(", ")))
}

struct ReadBlock {
    idx: usize,
    header: String,
    body: String,
}

fn build_read_blocks(view: &RecallView<'_>, indices: &[usize]) -> Vec<ReadBlock> {
    let mut blocks = Vec::new();
    for &idx in indices {
        let msg = &view.messages[idx];
        let head_ref = ref_suffix(view, idx);
        let role = role_str(&msg.role);
        for block in msg.content.iter() {
            let kind = block_kind(block);
            let body = block_text(block);
            blocks.push(ReadBlock {
                idx,
                header: format!("{head_ref} {role} {kind}"),
                body,
            });
        }
    }
    blocks
}

fn truncate_chars(s: &str, max_chars: usize) -> (String, bool) {
    if s.chars().count() <= max_chars {
        return (s.to_string(), false);
    }
    (s.chars().take(max_chars).collect(), true)
}

fn clip_at_bytes(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_string()
}

fn ignored_note(ignored: &Map<String, Value>) -> Option<String> {
    if ignored.is_empty() {
        return None;
    }
    let keys: Vec<String> = ignored
        .iter()
        .map(|(k, v)| format!("{k}={}", v.to_string()))
        .collect();
    let joined = keys.join(", ");
    let (short, _) = truncate_chars(&joined, 400);
    Some(format!("[ignored: {short}]"))
}

// ---------------------------------------------------------------------------
// read
// ---------------------------------------------------------------------------

/// Minimum characters worth emitting for a clipped block.
const READ_MIN_CLIP_CHARS: usize = 200;

/// Execute the `read` action: originals verbatim within a token budget.
pub fn read_action(parsed: &ParsedRecallInput, view: &RecallView<'_>) -> Result<String, String> {
    let len = view.messages.len();
    let context = context_header(view);
    if len == 0 {
        return Ok(format!(
            "{context}\n[read: transcript is empty; no messages to read]\n[end of range]"
        ));
    }
    let (indices, label) = resolve_refs(view, &parsed.refs)?;
    let blocks = build_read_blocks(view, &indices);
    let total_chars: usize = blocks
        .iter()
        .map(|b| b.header.chars().count() + b.body.chars().count() + 2)
        .sum();
    let budget_chars = parsed.budget_tokens.saturating_mul(CHARS_PER_TOKEN);
    let total_tokens = total_chars.div_ceil(CHARS_PER_TOKEN).max(1);
    let pages = total_tokens.div_ceil(parsed.budget_tokens).max(1);

    let mut start_block = 0usize;
    let mut notice: Option<String> = None;
    if let Some(cursor) = &parsed.cursor {
        let mut idx = parse_cursor(cursor)?;
        if idx >= len {
            notice = Some(format!(
                "cursor {} is past the end ({}); showing the last page instead",
                message_ref(idx),
                legal_bounds_note(view)
            ));
            idx = len - 1;
        }
        start_block = blocks.partition_point(|b| b.idx < idx);
        if start_block >= blocks.len() {
            start_block = blocks.len().saturating_sub(1);
        }
    }

    let chars_before: usize = blocks[..start_block]
        .iter()
        .map(|b| b.header.chars().count() + b.body.chars().count() + 2)
        .sum();
    let part = (chars_before / budget_chars.max(1) + 1).min(pages);

    let mut used = 0usize;
    let mut out_blocks: Vec<String> = Vec::new();
    let mut next_ref: Option<String> = None;
    let mut emitted_any = false;
    let mut i = start_block;
    while i < blocks.len() {
        let block = &blocks[i];
        let rendered = format!("{}\n{}", block.header, block.body);
        let cost = rendered.chars().count() + 2;
        if used + cost <= budget_chars {
            used += cost;
            out_blocks.push(rendered);
            emitted_any = true;
            i += 1;
            continue;
        }
        let remaining = budget_chars.saturating_sub(used);
        if remaining >= READ_MIN_CLIP_CHARS || !emitted_any {
            let header_cost = block.header.chars().count() + 1;
            let body_budget = remaining
                .saturating_sub(header_cost)
                .max(READ_MIN_CLIP_CHARS)
                .min(budget_chars.saturating_sub(header_cost).max(READ_MIN_CLIP_CHARS));
            let total_body_chars = block.body.chars().count();
            if total_body_chars > body_budget {
                let (clipped, _) = truncate_chars(&block.body, body_budget);
                let ref_str = message_ref(block.idx);
                out_blocks.push(format!(
                    "{}\n{clipped}\n[clipped at {} of {} chars; next_cursor={ref_str}; pass the cursor (optionally with a larger budget_tokens) to continue]",
                    block.header,
                    clipped.chars().count(),
                    total_body_chars
                ));
                next_ref = Some(ref_str);
                i += 1;
            }
        }
        if next_ref.is_none() && i < blocks.len() {
            next_ref = Some(message_ref(blocks[i].idx));
        }
        break;
    }
    let range_header = match &next_ref {
        Some(next) => format!(
            "[read {label} part {part}/{pages}; budget {} tokens; next={next}]",
            fmt_budget(parsed.budget_tokens)
        ),
        None => format!(
            "[read {label} part {part}/{pages}; budget {} tokens]",
            fmt_budget(parsed.budget_tokens)
        ),
    };

    let mut out = String::new();
    out.push_str(&context);
    out.push('\n');
    out.push_str(&range_header);
    out.push('\n');
    if let Some(n) = &notice {
        out.push_str(&format!("[{n}]\n"));
    }
    out.push_str(&out_blocks.join("\n\n"));
    if !out_blocks.is_empty() {
        out.push('\n');
    }
    if next_ref.is_none() {
        out.push_str("[end of range]\n");
    }
    if let Some(note) = ignored_note(&parsed.ignored) {
        out.push_str(&note);
        out.push('\n');
    }

    if out.len() > RECALL_OUTPUT_BYTES {
        let clipped = clip_at_bytes(&out, RECALL_OUTPUT_BYTES);
        return Ok(format!(
            "{clipped}\n[truncated to {RECALL_OUTPUT_BYTES} bytes; pass a smaller budget_tokens or use the cursor]"
        ));
    }
    Ok(out)
}

/// Dispatch a raw `recall` input against a view.
pub fn execute(input: &Value, view: &RecallView<'_>) -> Result<String, String> {
    let parsed = parse_input(input)?;
    match parsed.scope.as_str() {
        "current" => {}
        "past" | "all" => {
            return Err(format!(
                "scope={} is not implemented in recall yet: it delegates to the session_search backend (include_current=false for past, true for all); use the session_search tool instead",
                parsed.scope
            ));
        }
        other => return Err(format!("unknown scope \"{other}\"")),
    }
    match parsed.action {
        RecallAction::Read => read_action(&parsed, view),
        RecallAction::Search => search_action(&parsed, view),
        RecallAction::Status => status_action(&parsed, view),
    }
}

// ---------------------------------------------------------------------------
// search
// ---------------------------------------------------------------------------

const STOPWORDS: &[&str] = &[
    "the", "a", "an", "of", "to", "in", "and", "or", "is", "are", "was", "were",
    "be", "been", "being", "it", "its", "for", "on", "with", "that", "this",
    "these", "those", "as", "at", "by", "from", "i", "you", "we", "they", "he",
    "she", "not", "but", "have", "has", "had", "do", "does", "did", "will",
    "would", "can", "could", "should", "if", "then", "than", "so", "such",
    "there", "here", "what", "which", "who", "how", "when", "where", "why",
    "all", "any", "both", "each", "few", "more", "most", "other", "some",
    "only", "own", "same", "too", "very", "just", "also", "into", "over",
    "under", "again", "once", "about", "above", "after", "before", "up", "down",
];

fn is_cjk(c: char) -> bool {
    matches!(
        c as u32,
        0x3040..=0x30FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xAC00..=0xD7AF | 0xF900..=0xFAFF
    )
}

fn is_thai(c: char) -> bool {
    matches!(c as u32, 0x0E00..=0x0E7F)
}

fn looks_base64(run: &str) -> bool {
    if run.len() < 40 {
        return false;
    }
    let has_alpha = run.chars().any(|c| c.is_ascii_alphabetic());
    let has_digit = run.chars().any(|c| c.is_ascii_digit());
    let has_punct = run.contains('+') || run.contains('/') || run.contains('=');
    (has_alpha && has_digit) || (has_punct && has_alpha && run.len() >= 60)
}

/// Remove long base64-like runs so encoded blobs do not dominate the index.
pub fn strip_base64(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut run = String::new();
    let flush = |run: &mut String, out: &mut String| {
        if !run.is_empty() {
            if looks_base64(run) {
                out.push(' ');
            } else {
                out.push_str(run);
            }
            run.clear();
        }
    };
    for c in text.chars() {
        if c.is_ascii_alphanumeric() || c == '+' || c == '/' || c == '=' {
            run.push(c);
        } else {
            flush(&mut run, &mut out);
            out.push(c);
        }
    }
    flush(&mut run, &mut out);
    out
}

/// Tokenize text into Unicode words, CJK/Thai bigrams, base64-stripped.
pub fn tokenize(text: &str) -> Vec<String> {
    let cleaned = strip_base64(text);
    let chars: Vec<char> = cleaned.chars().collect();
    let mut tokens = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if is_cjk(c) || is_thai(c) {
            let start = i;
            while i < chars.len() && (is_cjk(chars[i]) || is_thai(chars[i])) && is_cjk(chars[i]) == is_cjk(c) {
                i += 1;
            }
            let run = &chars[start..i];
            if run.len() == 1 {
                tokens.push(run[0].to_string());
            } else {
                for w in run.windows(2) {
                    tokens.push(format!("{}{}", w[0], w[1]));
                }
            }
        } else if c.is_alphanumeric() {
            let start = i;
            while i < chars.len() && chars[i].is_alphanumeric() && !is_cjk(chars[i]) && !is_thai(chars[i]) {
                i += 1;
            }
            let word: String = chars[start..i].iter().collect();
            tokens.push(word.to_lowercase());
        } else {
            i += 1;
        }
    }
    tokens
}

fn query_terms(query: &str) -> Vec<String> {
    let all = tokenize(query);
    let mut filtered: Vec<String> = all
        .iter()
        .filter(|t| !STOPWORDS.contains(&t.as_str()))
        .cloned()
        .collect();
    if filtered.is_empty() {
        filtered = all;
    }
    let mut seen = std::collections::HashSet::new();
    filtered.retain(|t| seen.insert(t.clone()));
    filtered
}

/// Conservative regex safety check: rejects nested quantifiers, repeated
/// alternations, and stacked quantifiers that can blow up backtracking.
pub fn regex_is_safe(pattern: &str) -> bool {
    if pattern.len() > 500 || pattern.is_empty() {
        return false;
    }
    let chars: Vec<char> = pattern.chars().collect();
    let mut stack: Vec<(bool, bool)> = Vec::new(); // (has_quantifier, has_alternation)
    let mut prev_quantifier = false;
    let mut in_class = false;
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if in_class {
            if c == ']' {
                in_class = false;
            }
            i += 1;
            continue;
        }
        match c {
            '\\' => {
                i += 2;
                prev_quantifier = false;
                continue;
            }
            '[' => {
                in_class = true;
                prev_quantifier = false;
            }
            '(' => {
                stack.push((false, false));
                prev_quantifier = false;
            }
            ')' => {
                let Some((has_q, has_alt)) = stack.pop() else {
                    return false;
                };
                let next = chars.get(i + 1).copied();
                let repeated = matches!(next, Some('*') | Some('+') | Some('?') | Some('{'));
                if repeated && (has_q || has_alt) {
                    return false;
                }
                prev_quantifier = false;
            }
            '|' => {
                if let Some(top) = stack.last_mut() {
                    top.1 = true;
                }
                prev_quantifier = false;
            }
            '*' | '+' | '?' => {
                if prev_quantifier {
                    return false;
                }
                if let Some(top) = stack.last_mut() {
                    top.0 = true;
                }
                prev_quantifier = true;
            }
            '{' => {
                // Only treat as a quantifier when it looks like {n} or {n,m}.
                let rest: String = chars[i + 1..].iter().collect();
                let close = rest.find('}');
                let is_quant = close.is_some_and(|end| {
                    let body = &rest[..end];
                    !body.is_empty()
                        && body
                            .chars()
                            .all(|ch| ch.is_ascii_digit() || ch == ',')
                });
                if is_quant {
                    if prev_quantifier {
                        return false;
                    }
                    if let Some(top) = stack.last_mut() {
                        top.0 = true;
                    }
                    prev_quantifier = true;
                    i += 1 + close.unwrap();
                    continue;
                }
                prev_quantifier = false;
            }
            _ => {
                prev_quantifier = false;
            }
        }
        i += 1;
    }
    stack.is_empty()
}

struct SearchDoc {
    msg_idx: usize,
    block_idx: usize,
    role: &'static str,
    kind: &'static str,
    fold: Option<u64>,
    folded: bool,
    active: bool,
    text: String,
    n_chars: usize,
    tf: std::collections::HashMap<String, u32>,
    len: usize,
}

fn build_search_docs(parsed: &ParsedRecallInput, view: &RecallView<'_>) -> Vec<SearchDoc> {
    let mut docs = Vec::new();
    for (msg_idx, msg) in view.messages.iter().enumerate() {
        let role = role_str(&msg.role);
        if let Some(want) = &parsed.role {
            if want != role {
                continue;
            }
        }
        let fold = fold_covering(view, msg_idx);
        let active = !view
            .folds
            .iter()
            .any(|f| f.active && f.start <= msg_idx && msg_idx <= f.end);
        for (block_idx, block) in msg.content.iter().enumerate() {
            let kind = block_kind(block);
            if !parsed.include_tools && matches!(kind, "tool_use" | "tool_result") {
                continue;
            }
            let text = block_text(block);
            let tokens = tokenize(&text);
            let mut tf = std::collections::HashMap::new();
            for t in &tokens {
                *tf.entry(t.clone()).or_insert(0) += 1;
            }
            docs.push(SearchDoc {
                msg_idx,
                block_idx,
                role,
                kind,
                fold,
                folded: fold.is_some(),
                active,
                n_chars: text.chars().count(),
                text,
                tf,
                len: tokens.len(),
            });
        }
    }
    docs
}

fn region_matches(doc: &SearchDoc, region: &str) -> bool {
    match region {
        "folded" => doc.folded,
        "active" => doc.active,
        _ => true,
    }
}

fn make_snippet(text: &str, match_char: Option<usize>) -> (String, bool) {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= SNIPPET_CHARS {
        return (text.to_string(), false);
    }
    let pos = match_char.unwrap_or(0).min(chars.len());
    let start = pos.saturating_sub(SNIPPET_CHARS / 3);
    let end = (start + SNIPPET_CHARS).min(chars.len());
    let start = end.saturating_sub(SNIPPET_CHARS).min(start);
    let mut snippet = String::new();
    if start > 0 {
        snippet.push_str("...");
    }
    snippet.extend(&chars[start..end]);
    if end < chars.len() {
        snippet.push_str("...");
    }
    (snippet, true)
}

fn first_match_char(text: &str, terms: &[String]) -> Option<usize> {
    let lower = text.to_lowercase();
    let mut best: Option<usize> = None;
    for term in terms {
        if let Some(byte_pos) = lower.find(term.as_str()) {
            let char_pos = lower[..byte_pos].chars().count();
            best = Some(best.map_or(char_pos, |b| b.min(char_pos)));
        }
    }
    best
}

fn parse_search_cursor(cursor: &str) -> Result<usize, String> {
    let raw = cursor.trim();
    let raw = raw.strip_prefix('o').unwrap_or(raw);
    raw.parse::<usize>()
        .map_err(|_| format!("invalid search cursor \"{cursor}\": expected o<offset> (from next_cursor)"))
}

/// Execute the `search` action: BM25-lite ranking over content blocks.
pub fn search_action(parsed: &ParsedRecallInput, view: &RecallView<'_>) -> Result<String, String> {
    let query = parsed
        .query
        .as_deref()
        .map(str::trim)
        .unwrap_or("");
    if query.is_empty() {
        return Err("search requires a non-empty `query`".to_string());
    }
    let docs = build_search_docs(parsed, view);
    let terms = query_terms(query);
    let mut note: Option<String> = None;

    // Ranked: (score, doc index, match char position)
    let mut ranked: Vec<(f64, usize, Option<usize>)> = Vec::new();
    let mut total_matching_terms = terms.len();

    if parsed.regex {
        let compiled = if regex_is_safe(query) {
            regex::Regex::new(query).ok()
        } else {
            None
        };
        match compiled {
            Some(re) => {
                for (di, doc) in docs.iter().enumerate() {
                    if !region_matches(doc, &parsed.region) {
                        continue;
                    }
                    let count = re.find_iter(&doc.text).take(100).count();
                    if count == 0 {
                        continue;
                    }
                    let pos = re.find(&doc.text).map(|m| doc.text[..m.start()].chars().count());
                    let score = 1.0 + 0.05 * (count.min(50) as f64);
                    ranked.push((score, di, pos));
                }
                total_matching_terms = 1;
            }
            None => {
                let reason = if regex_is_safe(query) {
                    "regex did not compile"
                } else {
                    "regex rejected as unsafe (possible catastrophic backtracking)"
                };
                note = Some(format!("{reason}; fell back to keyword search"));
                let kw = query_terms(query);
                total_matching_terms = kw.len();
                ranked = bm25_rank(&docs, &kw, &parsed.region);
            }
        }
    } else {
        ranked = bm25_rank(&docs, &terms, &parsed.region);
    }

    // Deterministic ordering: score desc, recency desc, block order asc.
    ranked.sort_by(|a, b| {
        b.0.total_cmp(&a.0)
            .then_with(|| docs[b.1].msg_idx.cmp(&docs[a.1].msg_idx))
            .then_with(|| docs[a.1].block_idx.cmp(&docs[b.1].block_idx))
            .then_with(|| docs[a.1].msg_idx.cmp(&docs[b.1].msg_idx))
    });

    if let Some(top) = ranked.first() {
        let floor = top.0 * RELATIVE_FLOOR;
        ranked.retain(|r| r.0 >= floor);
    }
    let total = ranked.len();

    // Weak-match note: every query term exists somewhere, but no single block
    // matched them all (or no hits at all).
    if total == 0 {
        let present = terms.iter().filter(|t| docs.iter().any(|d| d.tf.contains_key(*t))).count();
        if !terms.is_empty() && present == terms.len() {
            note = Some(format!(
                "all {} query terms occur in the transcript, but no block matched; try a shorter query or read the nearest ref",
                terms.len()
            ));
        }
    } else if !parsed.regex && total_matching_terms > 1 {
        let best_doc = &docs[ranked[0].1];
        let matched = terms
            .iter()
            .filter(|t| best_doc.tf.contains_key(*t))
            .count();
        if matched < terms.len() {
            note = Some(format!(
                "weak match: all {} query terms occur somewhere, but the best hit {} matched only {matched}/{}; best ref={}",
                terms.len(),
                message_ref(best_doc.msg_idx),
                terms.len(),
                message_ref(best_doc.msg_idx)
            ));
        }
    }

    // Cursor paging (widen-on-empty: past-end cursor returns the last page).
    let limit = parsed.limit.clamp(1, SEARCH_LIMIT_MAX);
    let mut offset = 0usize;
    if let Some(cursor) = &parsed.cursor {
        offset = parse_search_cursor(cursor)?;
        if offset >= total && total > 0 {
            let clamped = total.saturating_sub(limit);
            let notice = format!(
                "cursor {cursor} is past the end ({total} hits); showing the last page"
            );
            note = Some(match note {
                Some(prev) => format!("{prev}; {notice}"),
                None => notice,
            });
            offset = clamped;
        } else if offset > total {
            offset = total;
        }
    }
    let page: Vec<_> = ranked.iter().skip(offset).take(limit).collect();
    let returned = page.len();
    let truncated = offset + returned < total;
    let next_cursor = if truncated {
        Some(format!("o{}", offset + returned))
    } else {
        None
    };

    let mut hits = Vec::with_capacity(returned);
    for (score, di, pos) in page {
        let doc = &docs[*di];
        let match_pos = pos.or_else(|| first_match_char(&doc.text, &terms));
        let (snippet, content_incomplete) = make_snippet(&doc.text, match_pos);
        let score = (*score * 10_000.0).round() / 10_000.0;
        hits.push(json!({
            "ref": message_ref(doc.msg_idx),
            "fold": doc.fold,
            "role": doc.role,
            "kind": doc.kind,
            "score": score,
            "snippet": snippet,
            "n_chars": doc.n_chars,
            "content_incomplete": content_incomplete,
        }));
    }

    let mut out = json!({
        "context": context_header(view),
        "query": query,
        "scope": parsed.scope,
        "region": parsed.region,
        "total": total,
        "returned": returned,
        "truncated": truncated,
        "next_cursor": next_cursor,
        "hits": hits,
    });
    if let Some(note) = &note {
        out["note"] = json!(note);
    }
    if !parsed.ignored.is_empty() {
        out["ignored"] = Value::Object(parsed.ignored.clone());
    }
    serde_json::to_string_pretty(&out).map_err(|e| format!("failed to serialize search results: {e}"))
}

fn bm25_rank(
    docs: &[SearchDoc],
    terms: &[String],
    region: &str,
) -> Vec<(f64, usize, Option<usize>)> {
    if terms.is_empty() || docs.is_empty() {
        return Vec::new();
    }
    let n = docs.len() as f64;
    let avgdl = docs.iter().map(|d| d.len).sum::<usize>() as f64 / n;
    let mut df: std::collections::HashMap<&str, u32> = std::collections::HashMap::new();
    for term in terms {
        let count = docs.iter().filter(|d| d.tf.contains_key(term)).count() as u32;
        df.insert(term.as_str(), count);
    }
    let mut ranked = Vec::new();
    for (di, doc) in docs.iter().enumerate() {
        if !region_matches(doc, region) {
            continue;
        }
        let mut score = 0.0f64;
        let mut matched = 0usize;
        for term in terms {
            let Some(&tf) = doc.tf.get(term) else {
                continue;
            };
            matched += 1;
            let doc_freq = *df.get(term.as_str()).unwrap_or(&0) as f64;
            let idf = (1.0 + (n - doc_freq + 0.5) / (doc_freq + 0.5)).ln();
            let tf = tf as f64;
            let dl = doc.len as f64;
            let denom = tf + BM25_K1 * (1.0 - BM25_B + BM25_B * dl / avgdl.max(1.0));
            score += idf * tf * (BM25_K1 + 1.0) / denom;
        }
        if matched == 0 {
            continue;
        }
        // Field-coverage boost: blocks matching more query terms rank higher.
        let coverage = matched as f64 / terms.len() as f64;
        score *= 1.0 + 0.3 * coverage;
        let pos = first_match_char(&doc.text, terms);
        ranked.push((score, di, pos));
    }
    ranked
}


pub fn status_action(parsed: &ParsedRecallInput, view: &RecallView<'_>) -> Result<String, String> {
    let len = view.messages.len();
    let active_count = view.folds.iter().filter(|f| f.active).count();

    let context = match view.snapshot {
        Some(s) => json!({
            "observed": s.observed_tokens,
            "estimated": s.estimated_tokens,
            "effective": s.effective_tokens(),
            "limit": s.limit,
            "source": s.source.as_str(),
            "revision": s.revision,
            "calibration": s.calibration,
            "folds": s.active_folds,
            "saved_chars": s.folded_chars_saved,
            "summary_chars": s.summary_chars,
            "compacted_count": s.compacted_count,
        }),
        None => {
            let estimated = view
                .messages
                .iter()
                .map(message_char_count)
                .sum::<usize>()
                / CHARS_PER_TOKEN;
            json!({
                "observed": null,
                "estimated": estimated,
                "effective": estimated,
                "limit": null,
                "source": "estimated",
                "revision": null,
                "calibration": null,
                "folds": active_count,
                "saved_chars": null,
                "summary_chars": null,
                "compacted_count": view.compacted_count,
                "header": context_header(view),
            })
        }
    };

    let pins: Vec<Value> = view
        .pins
        .iter()
        .map(|&(start, end)| {
            json!({
                "start": start,
                "end": end,
                "range": ref_range(start, end),
            })
        })
        .collect();

    let folds: Vec<Value> = view
        .folds
        .iter()
        .map(|f| {
            let children: Vec<u64> = view
                .folds
                .iter()
                .filter(|g| g.superseded_by == Some(f.id))
                .map(|g| g.id)
                .collect();
            let chars = f.summary.chars().count();
            json!({
                "id": f.id,
                "ref": format!("f{}", f.id),
                "range": ref_range(f.start, f.end.min(len.saturating_sub(1))),
                "start": f.start,
                "end": f.end,
                "active": f.active,
                "auto": f.auto,
                "kind": f.kind.as_str(),
                "parent": f.superseded_by,
                "children": children,
                "summary_chars": chars,
                "summary_tokens": chars / CHARS_PER_TOKEN,
            })
        })
        .collect();

    let candidates: Vec<Value> = view
        .candidates
        .iter()
        .map(|c| {
            json!({
                "start": c.start,
                "end": c.end,
                "range": ref_range(c.start, c.end),
                "msgs": c.msgs(),
                "tokens": c.tokens,
                "tool_percent": c.tool_percent(),
            })
        })
        .collect();

    let turns = if view.turns > 0 {
        view.turns
    } else {
        view.messages
            .iter()
            .filter(|m| m.role == Role::User)
            .count()
    };

    let last_fold = view.folds.iter().map(|f| f.id).max();

    let mut out = json!({
        "context": context,
        "pins": pins,
        "folds": folds,
        "candidates": candidates,
        "boundary": {
            "keep_messages": view.boundary.keep_messages,
            "keep_tail_tokens": view.boundary.keep_tail_tokens,
            "compacted_count": view.boundary.compacted_count,
            "first_foldable": view.boundary.first_foldable,
            "first_foldable_ref": message_ref(view.boundary.first_foldable),
        },
        "session": {
            "turns": turns,
            "messages": len,
        },
        "last_fold": last_fold,
    });

    if !parsed.ignored.is_empty() {
        out["ignored"] = Value::Object(parsed.ignored.clone());
    }

    Ok(serde_json::to_string_pretty(&out).map_err(|e| e.to_string())?)
}

/// `"m00040..m00092"` for an inclusive range.
fn ref_range(start: usize, end: usize) -> String {
    format!("{}..{}", message_ref(start), message_ref(end.max(start)))
}

/// Verify refs inside a fold summary (plan 8.7).
///
/// `resolve` answers whether message index `idx` still exists in the session's
/// ref map. Unresolvable `mNNNNN` tokens are rewritten to `[unverified: mNNNNN]`;
/// with `strict = true` the call fails instead and lists them. `range` is the
/// folded inclusive range, used in diagnostics.
pub fn verify_summary_refs(
    summary: &str,
    range: (usize, usize),
    resolve: &dyn Fn(usize) -> bool,
    strict: bool,
) -> Result<String, String> {
    let chars: Vec<char> = summary.chars().collect();
    let mut out = String::new();
    let mut unverified: Vec<String> = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == 'm' {
            let prev_ok = i == 0 || !chars[i - 1].is_alphanumeric();
            let mut j = i + 1;
            while j < chars.len() && chars[j].is_ascii_digit() {
                j += 1;
            }
            let digits = j - (i + 1);
            let next_ok = j >= chars.len() || !chars[j].is_alphanumeric();
            if prev_ok && next_ok && (1..=6).contains(&digits) {
                let digits_s: String = chars[i + 1..j].iter().collect();
                let token: String = chars[i..j].iter().collect();
                let num: usize = digits_s.parse().unwrap_or(0);
                if num >= 1 && resolve(num - 1) {
                    out.push_str(&token);
                } else if strict {
                    unverified.push(token);
                } else {
                    out.push_str(&format!("[unverified: {token}]"));
                }
                i = j;
                continue;
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    if strict && !unverified.is_empty() {
        return Err(format!(
            "summary references unverified refs {} (folded range {}..{}); fix or drop them before committing the fold",
            unverified.join(", "),
            message_ref(range.0),
            message_ref(range.1.max(range.0))
        ));
    }
    Ok(out)
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn infers_action_from_present_fields() {
        assert_eq!(
            parse_input(&json!({})).unwrap().action,
            RecallAction::Status
        );
        assert_eq!(
            parse_input(&json!({"query": "error parsing"})).unwrap().action,
            RecallAction::Search
        );
        assert_eq!(
            parse_input(&json!({"refs": ["m00001"]})).unwrap().action,
            RecallAction::Read
        );
        assert_eq!(
            parse_input(&json!({"turns": {"start": 0, "end": 3}}))
                .unwrap()
                .action,
            RecallAction::Read
        );
        assert_eq!(
            parse_input(&json!({"stats": true})).unwrap().action,
            RecallAction::Status
        );
        // stats wins over a stray query
        assert_eq!(
            parse_input(&json!({"stats": true, "query": "x"}))
                .unwrap()
                .action,
            RecallAction::Status
        );
        // empty query falls through to status
        assert_eq!(
            parse_input(&json!({"query": "   "})).unwrap().action,
            RecallAction::Status
        );
    }

    #[test]
    fn explicit_action_runs_and_unused_fields_are_echoed() {
        let parsed = parse_input(&json!({
            "action": "read",
            "refs": ["m00001"],
            "query": "unused query",
            "stats": true,
            "mystery": 7
        }))
        .unwrap();
        assert_eq!(parsed.action, RecallAction::Read);
        assert!(parsed.action_explicit);
        assert!(parsed.query.is_none());
        assert_eq!(parsed.ignored.get("query"), Some(&json!("unused query")));
        assert_eq!(parsed.ignored.get("stats"), Some(&json!(true)));
        assert_eq!(parsed.ignored.get("mystery"), Some(&json!(7)));
        assert!(!parsed.ignored.contains_key("refs"));

        let parsed = parse_input(&json!({
            "action": "status",
            "refs": ["m00001"],
            "stats": true
        }))
        .unwrap();
        assert!(parsed.refs.is_empty());
        assert_eq!(parsed.ignored.get("refs"), Some(&json!(["m00001"])));
        assert!(!parsed.ignored.contains_key("stats"));
    }

    #[test]
    fn rejects_unknown_action_and_bad_types() {
        assert!(parse_input(&json!({"action": "dance"})).is_err());
        assert!(parse_input(&json!({"query": 12})).is_err());
        assert!(parse_input(&json!({"action": "search", "region": "nowhere"})).is_err());
        assert!(parse_input(&json!({"action": "search", "role": "system"})).is_err());
        assert!(parse_input(&json!({"action": "read", "refs": "m00001", "budget_tokens": 0})).is_err());
        assert!(parse_input(&json!({"scope": "elsewhere"})).is_err());
        assert!(parse_input(&json!("nope")).is_err());
    }

    #[test]
    fn reads_ref_grammar_inclusive_and_fold_and_cross_session() {
        assert_eq!(
            parse_ref_token("m00001").unwrap(),
            RefItem::Message(0)
        );
        assert_eq!(
            parse_ref_token("m00040").unwrap(),
            RefItem::Message(39)
        );
        assert_eq!(
            parse_ref_token("m00040..m00092").unwrap(),
            RefItem::Range(39, 91)
        );
        assert_eq!(parse_ref_token("f12").unwrap(), RefItem::Fold(12));
        assert_eq!(
            parse_ref_token("f5..f9").unwrap(),
            RefItem::FoldRange(5, 9)
        );
        assert_eq!(
            parse_ref_token("sess_abc123:m00007").unwrap(),
            RefItem::CrossSession {
                session: "abc123".to_string(),
                message: 6
            }
        );
        assert_eq!(
            parse_ref_token("m00040").unwrap().render(),
            "m00040"
        );
        assert_eq!(
            RefItem::Range(39, 91).render(),
            "m00040..m00092"
        );
        assert_eq!(RefItem::Fold(12).render(), "f12");
        assert_eq!(
            RefItem::CrossSession {
                session: "s".to_string(),
                message: 0
            }
            .render(),
            "sess_s:m00001"
        );
        let round = parse_ref_token(&RefItem::Range(0, 4).render()).unwrap();
        assert_eq!(round, RefItem::Range(0, 4));
    }

    #[test]
    fn rejects_bad_refs() {
        assert!(parse_ref_token("m00092..m00040").is_err());
        assert!(parse_ref_token("f9..f2").is_err());
        assert!(parse_ref_token("m00000").is_err());
        assert!(parse_ref_token("hello").is_err());
        assert!(parse_ref_token("sess_:m00001").is_err());
        assert!(parse_ref_token("other:m00001").is_err());
        assert!(parse_ref_token("meta:m00001").is_err());
    }

    #[test]
    fn parse_refs_accepts_strings_arrays_and_separators() {
        let refs = parse_refs(Some(&json!("m00001, m00003..m00004 f12"))).unwrap();
        assert_eq!(
            refs,
            vec![
                RefItem::Message(0),
                RefItem::Range(2, 3),
                RefItem::Fold(12)
            ]
        );
        let refs = parse_refs(Some(&json!(["m00002", "m00005..m00006"]))).unwrap();
        assert_eq!(refs, vec![RefItem::Message(1), RefItem::Range(4, 5)]);
        assert!(parse_refs(None).unwrap().is_empty());
        assert!(parse_refs(Some(&json!([]))).unwrap().is_empty());
        assert!(parse_refs(Some(&json!([5]))).is_err());
        assert!(parse_refs(Some(&json!(7))).is_err());
    }

    #[test]
    fn legacy_turns_are_zero_based_exclusive_and_budgets_clamp() {
        let parsed = parse_input(&json!({
            "turns": {"start": 2, "end": 5},
            "budget_tokens": 60000,
            "limit": 500,
            "context_before": 2,
            "include_current": true
        }))
        .unwrap();
        assert_eq!(parsed.action, RecallAction::Read);
        assert_eq!(parsed.turns, Some((2, 5)));
        assert_eq!(parsed.refs, vec![RefItem::Range(2, 4)]);
        assert_eq!(parsed.budget_tokens, READ_BUDGET_MAX);
        assert!(parsed.budget_tokens_explicit);
        // limit is a search field, so unused for read and echoed
        assert_eq!(parsed.ignored.get("limit"), Some(&json!(500)));
        assert_eq!(parsed.ignored.get("context_before"), Some(&json!(2)));
        assert_eq!(parsed.ignored.get("include_current"), Some(&json!(true)));

        let search = parse_input(&json!({
            "query": "x",
            "limit": 500
        }))
        .unwrap();
        assert_eq!(search.limit, SEARCH_LIMIT_MAX);
        assert!(search.limit_explicit);

        let defaults = parse_input(&json!({"action": "read", "refs": ["m00001"]})).unwrap();
        assert_eq!(defaults.budget_tokens, READ_BUDGET_DEFAULT);
        assert!(!defaults.budget_tokens_explicit);

        assert!(parse_input(&json!({"turns": {"start": 4, "end": 1}})).is_err());
        assert!(parse_input(&json!({"turns": {"start": 4}})).is_err());
        assert!(parse_input(&json!({"turns": 4})).is_err());
    }

    #[test]
    fn description_first_sentence_within_limit() {
        let first = DESCRIPTION.split('.').next().unwrap();
        let words = first.split_whitespace().count();
        assert!(words <= 20, "first sentence has {words} tokens: {first}");
        assert!(DESCRIPTION.len() <= 4096);
    }

    // -- read ---------------------------------------------------------------

    fn fold(id: u64, start: usize, end: usize) -> ContextFold {
        ContextFold {
            id,
            start,
            end,
            summary: format!("summary of {start}..{end}"),
            active: true,
            auto: false,
            kind: Default::default(),
            superseded_by: None,
        }
    }

    fn transcript(n: usize, text_len: usize) -> Vec<Message> {
        (0..n)
            .map(|i| {
                let body = format!("message {i} ").repeat(text_len / 10 + 1);
                Message::user(&body[..body.len().min(text_len)])
            })
            .collect()
    }

    #[test]
    fn read_pages_with_cursor_until_end() {
        let msgs = transcript(6, 200);
        let view = RecallView::new(&msgs, &[]);
        let first = execute(
            &json!({"refs": ["m00001..m00006"], "budget_tokens": 150}),
            &view,
        )
        .unwrap();
        assert!(first.contains("[context "), "{first}");
        assert!(first.contains("[read m00001..m00006 part 1/"), "{first}");
        assert!(first.contains("next=m0000"), "{first}");
        assert!(!first.contains("[ignored"), "consumed fields should not be echoed: {first}");
        let next = first
            .lines()
            .find_map(|l| l.split("next=").nth(1))
            .map(|s| s.trim_end_matches(']').to_string())
            .expect("next cursor");

        let mut seen = first.clone();
        let mut cursor = next;
        let mut pages = 1;
        loop {
            let page = execute(
                &json!({"action": "read", "refs": ["m00001..m00006"], "budget_tokens": 150, "cursor": cursor}),
                &view,
            )
            .unwrap();
            pages += 1;
            seen.push_str(&page);
            if page.contains("[end of range]") {
                break;
            }
            cursor = page
                .lines()
                .find_map(|l| l.split("next=").nth(1))
                .map(|s| s.trim_end_matches(']').to_string())
                .expect("next cursor on continuation");
            assert!(pages < 20, "paging did not terminate");
        }
        assert!(pages >= 2, "expected multiple pages");
        for i in 0..6 {
            let r = message_ref(i);
            assert_eq!(seen.matches(&format!("{r} user")).count(), 1, "ref {r} should appear once: {seen}");
        }
        // cursor stability: replaying the same cursor yields the same page
        let a = execute(
            &json!({"action": "read", "refs": ["m00001..m00006"], "budget_tokens": 150, "cursor": "m00003"}),
            &view,
        )
        .unwrap();
        let b = execute(
            &json!({"action": "read", "refs": ["m00001..m00006"], "budget_tokens": 150, "cursor": "m00003"}),
            &view,
        )
        .unwrap();
        assert_eq!(a, b);
    }

    #[test]
    fn read_clips_oversized_block_with_next_cursor() {
        let big = "x".repeat(5_000);
        let msgs = vec![Message::user(&big)];
        let view = RecallView::new(&msgs, &[]);
        let out = execute(
            &json!({"refs": ["m00001"], "budget_tokens": 100}),
            &view,
        )
        .unwrap();
        assert!(out.contains("[clipped at "), "{out}");
        assert!(out.contains("next_cursor=m00001"), "{out}");
        assert!(out.contains("next=m00001"), "{out}");
        assert!(out.contains("of 5000 chars"), "{out}");
        assert!(out.len() < 2_000, "clipped output stays near budget: {}", out.len());
    }

    #[test]
    fn read_fold_marker_and_fold_ref() {
        let msgs = transcript(4, 60);
        let folds = vec![fold(12, 1, 2)];
        let view = RecallView::new(&msgs, &folds);
        let single = execute(&json!({"refs": ["m00002"]}), &view).unwrap();
        assert!(single.contains("m00002 (inside fold f12) user text"), "{single}");
        let outside = execute(&json!({"refs": ["m00001"]}), &view).unwrap();
        assert!(!outside.contains("inside fold"), "{outside}");
        let folded = execute(&json!({"refs": ["f12"]}), &view).unwrap();
        assert!(folded.contains("[read f12 -> m00002..m00003 part 1/1"), "{folded}");
        assert!(folded.contains("m00002 (inside fold f12)"), "{folded}");
        assert!(folded.contains("m00003 (inside fold f12)"), "{folded}");
        assert!(folded.contains("[end of range]"), "{folded}");
        let missing = execute(&json!({"refs": ["f99"]}), &view).unwrap_err();
        assert!(missing.contains("fold f99 does not exist"), "{missing}");
        assert!(missing.contains("f12"), "{missing}");
    }

    #[test]
    fn read_out_of_range_lists_nearest_refs_and_boundary() {
        let msgs = transcript(4, 40);
        let view = RecallView::new(&msgs, &[]).with_boundary(RecallBoundary {
            keep_messages: 2,
            keep_tail_tokens: 1000,
            compacted_count: 1,
            first_foldable: 1,
        });
        let err = execute(&json!({"refs": ["m00099"]}), &view).unwrap_err();
        assert!(err.contains("does not exist"), "{err}");
        assert!(err.contains("Nearest legal refs: m00002, m00003, m00004"), "{err}");
        assert!(err.contains("compacted_count=1"), "{err}");
        assert!(err.contains("keep_messages=2"), "{err}");
        assert!(err.contains("first_foldable=m00002"), "{err}");
    }

    #[test]
    fn read_cross_session_and_past_scope_are_seams() {
        let msgs = transcript(3, 40);
        let view = RecallView::new(&msgs, &[]);
        let err = execute(&json!({"refs": ["sess_abc:m00001"]}), &view).unwrap_err();
        assert!(err.contains("session_search"), "{err}");
        assert!(err.contains("sess_abc:m00001"), "{err}");
        let err = execute(&json!({"query": "hello", "scope": "past"}), &view).unwrap_err();
        assert!(err.contains("session_search"), "{err}");
        assert!(err.contains("scope=past"), "{err}");
    }

    #[test]
    fn read_legacy_turns_window_and_byte_ceiling() {
        let msgs = transcript(8, 100);
        let view = RecallView::new(&msgs, &[]);
        let out = execute(&json!({"turns": {"start": 2, "end": 5}}), &view).unwrap();
        assert!(out.contains("m00003"), "{out}");
        assert!(out.contains("m00005"), "{out}");
        assert!(!out.contains("m00002 user"), "{out}");
        assert!(!out.contains("m00006 user"), "{out}");

        let many = transcript(400, 400);
        let view = RecallView::new(&many, &[]);
        let out = execute(
            &json!({"refs": ["m00001..m00400"], "budget_tokens": 12000}),
            &view,
        )
        .unwrap();
        assert!(
            out.len() <= RECALL_OUTPUT_BYTES + 200,
            "output {} bytes exceeds ceiling",
            out.len()
        );
        assert!(out.contains("next=") || out.contains("[truncated"), "{out}");
    }

    // -- search --------------------------------------------------------------

    fn custom_message(role: Role, blocks: Vec<ContentBlock>) -> Message {
        Message {
            role,
            content: blocks.into(),
            timestamp: None,
            tool_duration_ms: None,
        }
    }

    fn search_json(view: &RecallView<'_>, input: Value) -> Value {
        let out = execute(&input, view).unwrap_or_else(|e| panic!("search failed: {e}"));
        serde_json::from_str(&out).expect("search returns JSON")
    }

    fn hit_refs(hits: &Value) -> Vec<String> {
        hits.as_array()
            .unwrap()
            .iter()
            .map(|h| h["ref"].as_str().unwrap().to_string())
            .collect()
    }

    #[test]
    fn search_multi_term_or_scores_and_is_deterministic() {
        let msgs = vec![
            Message::user("alpha beta gamma"),
            Message::user("alpha only"),
            Message::user("beta only"),
            Message::user("delta unrelated"),
        ];
        let view = RecallView::new(&msgs, &[]);
        let out = search_json(
            &view,
            json!({"query": "alpha gamma", "limit": 10}),
        );
        assert_eq!(out["total"], 2);
        assert_eq!(out["returned"], 2);
        assert_eq!(out["truncated"], false);
        assert!(out["next_cursor"].is_null());
        assert_eq!(out["scope"], "current");
        assert_eq!(out["region"], "all");
        let refs = hit_refs(&out["hits"]);
        // oracle: both terms beats single-term hits, OR matching is not exact-only
        assert_eq!(refs, vec!["m00001".to_string(), "m00002".to_string()], "{out}");
        let hits = out["hits"].as_array().unwrap();
        assert_eq!(hits[0]["kind"], "text");
        assert_eq!(hits[0]["role"], "user");
        assert!(hits[0]["score"].as_f64().unwrap() > hits[1]["score"].as_f64().unwrap());
        assert!(hits[0]["snippet"].as_str().unwrap().contains("alpha"));
        assert_eq!(hits[0]["n_chars"], "alpha beta gamma".len());
        assert_eq!(hits[0]["content_incomplete"], false);
        assert_eq!(hits[0]["fold"], Value::Null);
        // deterministic
        let again = search_json(&view, json!({"query": "alpha gamma", "limit": 10}));
        assert_eq!(out, again);
        // recency tie-break: equal scores prefer the newer message
        let tie = search_json(&view, json!({"query": "beta"}));
        assert_eq!(hit_refs(&tie["hits"]), vec!["m00003".to_string(), "m00001".to_string()]);
    }

    #[test]
    fn search_cjk_bigram_query_and_thai() {
        let msgs = vec![
            Message::user("错误处理需要谨慎"),
            Message::user("处理完毕"),
            Message::user("unrelated english text"),
        ];
        let view = RecallView::new(&msgs, &[]);
        let out = search_json(&view, json!({"query": "错误"}));
        assert_eq!(hit_refs(&out["hits"]), vec!["m00001".to_string()]);
        let out = search_json(&view, json!({"query": "错误处理"}));
        let refs = hit_refs(&out["hits"]);
        assert_eq!(refs[0], "m00001", "coverage prefers the block with both bigrams: {out}");
        assert!(refs.contains(&"m00002".to_string()), "{out}");
        assert!(!refs.contains(&"m00003".to_string()), "{out}");
        let toks = tokenize("错误处理");
        assert_eq!(toks, vec!["错误".to_string(), "误处".to_string(), "处理".to_string()]);

        let thai = vec![Message::user("การทดสอบระบบ"), Message::user("unrelated")];
        let view = RecallView::new(&thai, &[]);
        let out = search_json(&view, json!({"query": "การทดสอบ"}));
        assert_eq!(hit_refs(&out["hits"]), vec!["m00001".to_string()], "{out}");
    }

    #[test]
    fn search_indexes_tool_args_and_reasoning() {
        let msgs = vec![
            custom_message(
                Role::Assistant,
                vec![
                    ContentBlock::ReasoningTrace {
                        text: "deep thought about zanzibar".to_string(),
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "bash".to_string(),
                        input: json!({"command": "cargo test recall"}),
                        thought_signature: None,
                    },
                ],
            ),
            Message::tool_result("call_1", "test result: ok", false),
        ];
        let view = RecallView::new(&msgs, &[]);
        let out = search_json(&view, json!({"query": "cargo recall"}));
        let hits = out["hits"].as_array().unwrap();
        assert_eq!(hit_refs(&out["hits"]), vec!["m00001".to_string()]);
        assert_eq!(hits[0]["kind"], "tool_use");
        assert_eq!(hits[0]["role"], "assistant");
        assert!(hits[0]["snippet"].as_str().unwrap().contains("cargo test recall"));

        let out = search_json(&view, json!({"query": "zanzibar"}));
        assert_eq!(out["hits"][0]["kind"], "reasoning");

        let out = search_json(&view, json!({"query": "cargo recall", "include_tools": false}));
        assert_eq!(out["total"], 0, "{out}");
        assert!(out.get("ignored").is_none());

        let out = search_json(&view, json!({"query": "test result"}));
        assert_eq!(out["hits"][0]["kind"], "tool_result");
    }

    #[test]
    fn search_region_and_role_filters() {
        let msgs = vec![
            Message::user("needle in folded field"),
            Message::assistant_text("needle in active field"),
            Message::user("needle again in active"),
        ];
        let folds = vec![fold(3, 0, 0)];
        let view = RecallView::new(&msgs, &folds);
        let folded = search_json(&view, json!({"query": "needle", "region": "folded"}));
        assert_eq!(hit_refs(&folded["hits"]), vec!["m00001".to_string()], "{folded}");
        assert_eq!(folded["hits"][0]["fold"], 3);
        let active = search_json(&view, json!({"query": "needle", "region": "active"}));
        assert_eq!(
            hit_refs(&active["hits"]),
            vec!["m00003".to_string(), "m00002".to_string()],
            "{active}"
        );
        let users = search_json(&view, json!({"query": "needle", "role": "user"}));
        assert_eq!(
            hit_refs(&users["hits"]),
            vec!["m00003".to_string(), "m00001".to_string()],
            "{users}"
        );
        let all = search_json(&view, json!({"query": "needle"}));
        assert_eq!(all["total"], 3);
    }

    #[test]
    fn search_cursor_paging_limit_and_snippet_clip() {
        let big = format!("needle {}", "padding ".repeat(80));
        let mut msgs: Vec<Message> = (0..5).map(|_| Message::user(&big)).collect();
        msgs.push(Message::user("needle newest"));
        let view = RecallView::new(&msgs, &[]);
        let first = search_json(&view, json!({"query": "needle", "limit": 2}));
        assert_eq!(first["total"], 6);
        assert_eq!(first["returned"], 2);
        assert_eq!(first["truncated"], true);
        let cursor = first["next_cursor"].as_str().unwrap().to_string();
        assert_eq!(cursor, "o2");
        let second = search_json(
            &view,
            json!({"query": "needle", "limit": 2, "cursor": cursor}),
        );
        assert_eq!(second["returned"], 2);
        assert!(hit_refs(&first["hits"]).iter().all(|r| !hit_refs(&second["hits"]).contains(r)));
        let clipped_hit = first["hits"]
            .as_array()
            .unwrap()
            .iter()
            .find(|h| h["n_chars"].as_u64().unwrap() > SNIPPET_CHARS as u64)
            .expect("a long hit is on the first page");
        assert_eq!(clipped_hit["content_incomplete"], true, "{clipped_hit}");
        let snippet_chars = clipped_hit["snippet"].as_str().unwrap().chars().count() as u64;
        assert!(snippet_chars <= SNIPPET_CHARS as u64 + 6);
        assert!(clipped_hit["snippet"].as_str().unwrap().contains("needle"));
        // cursor past end shows the last page and says so
        let past = search_json(&view, json!({"query": "needle", "limit": 2, "cursor": "o99"}));
        assert_eq!(past["returned"], 2, "{past}");
        assert!(past["note"].as_str().unwrap().contains("past the end"), "{past}");
        let big_limit = search_json(&view, json!({"query": "needle", "limit": 500}));
        assert_eq!(big_limit["returned"], 6);
        assert_eq!(big_limit["truncated"], false);
    }

    #[test]
    fn search_weak_match_note_regex_and_no_hits() {
        let msgs = vec![
            Message::user("alpha lives here"),
            Message::user("beta lives there"),
            Message::user("error code err42 happened"),
        ];
        let view = RecallView::new(&msgs, &[]);
        let weak = search_json(&view, json!({"query": "alpha zanzibar beta"}));
        assert!(weak["total"].as_u64().unwrap() >= 1, "{weak}");
        let note = weak["note"].as_str().expect("weak note");
        assert!(note.contains("best ref=m00002"), "{weak}");
        assert_eq!(hit_refs(&weak["hits"])[0], "m00002");

        let none = search_json(&view, json!({"query": "nonexistentword"}));
        assert_eq!(none["total"], 0);
        assert_eq!(none["hits"].as_array().unwrap().len(), 0);
        assert!(none["next_cursor"].is_null());

        let re = search_json(&view, json!({"query": "err[0-9]+", "regex": true}));
        assert_eq!(hit_refs(&re["hits"]), vec!["m00003".to_string()], "{re}");

        let unsafe_re = search_json(&view, json!({"query": "(a+)+$", "regex": true}));
        assert!(unsafe_re["note"].as_str().unwrap().contains("unsafe"), "{unsafe_re}");
        assert!(!regex_is_safe("(a+)+"));
        assert!(!regex_is_safe("(a|a)*"));
        assert!(!regex_is_safe("a++"));
        assert!(regex_is_safe("err[0-9]+"));
        assert!(regex_is_safe("foo|bar"));

        let err = execute(&json!({"action": "search"}), &view).unwrap_err();
        assert!(err.contains("query"), "{err}");
    }

    // -- status --------------------------------------------------------------

    #[test]
    fn status_json_shape_without_snapshot() {
        let mut msgs = transcript(8, 100);
        msgs[1] = Message::assistant_text("second is assistant");
        let view = RecallView::new(&msgs, &[])
            .with_pins(&[(1, 2)])
            .with_candidates(&[FoldCandidate {
                start: 0,
                end: 3,
                tokens: 2500,
                tool_chars: 100,
                text_chars: 900,
            }])
            .with_boundary(RecallBoundary {
                keep_messages: 6,
                keep_tail_tokens: 1200,
                compacted_count: 0,
                first_foldable: 1,
            });
        let out = execute(&json!({"stats": true}), &view).unwrap();
        let v: Value = serde_json::from_str(&out).expect("status returns JSON");

        let ctx = &v["context"];
        assert!(ctx["observed"].is_null(), "{out}");
        assert!(ctx["estimated"].as_u64().unwrap() > 0, "{out}");
        assert_eq!(ctx["estimated"], ctx["effective"]);
        assert_eq!(ctx["source"], "estimated");
        assert_eq!(ctx["compacted_count"], 0);
        assert!(ctx["header"].as_str().unwrap().starts_with("[context "), "{out}");

        assert_eq!(v["pins"][0]["start"], 1);
        assert_eq!(v["pins"][0]["end"], 2);
        assert_eq!(v["pins"][0]["range"], "m00002..m00003");
        assert_eq!(v["folds"].as_array().unwrap().len(), 0);

        let c = &v["candidates"][0];
        assert_eq!(c["range"], "m00001..m00004");
        assert_eq!(c["msgs"], 4);
        assert_eq!(c["tokens"], 2500);
        assert_eq!(c["tool_percent"], 10);

        let b = &v["boundary"];
        assert_eq!(b["keep_messages"], 6);
        assert_eq!(b["keep_tail_tokens"], 1200);
        assert_eq!(b["compacted_count"], 0);
        assert_eq!(b["first_foldable"], 1);
        assert_eq!(b["first_foldable_ref"], "m00002");

        // turns derived from user messages when not given: 8 messages, one
        // replaced by an assistant message => 7 user turns.
        assert_eq!(v["session"]["turns"], 7);
        assert_eq!(v["session"]["messages"], 8);
        assert!(v["last_fold"].is_null());
    }

    #[test]
    fn status_with_snapshot_fold_tree_and_turns() {
        use crate::compaction::{ContextBuckets, ContextSnapshot, ContextSource};
        let msgs = transcript(10, 80);
        let mut child = fold(2, 2, 4);
        child.active = false;
        child.superseded_by = Some(1);
        let folds = vec![fold(1, 0, 4), child];
        let snap = ContextSnapshot {
            observed_tokens: Some(5_000),
            estimated_tokens: 4_800,
            source: ContextSource::Observed,
            calibration: 1.0,
            buckets: ContextBuckets::default(),
            folded_chars_saved: 2_000,
            active_folds: 1,
            compacted_count: 0,
            summary_chars: 300,
            revision: 7,
            limit: 200_000,
        };
        let view = RecallView::new(&msgs, &folds)
            .with_snapshot(&snap)
            .with_turns(4);
        let out = execute(&json!({"action": "status"}), &view).unwrap();
        let v: Value = serde_json::from_str(&out).unwrap();

        assert_eq!(v["context"]["observed"], 5_000);
        assert_eq!(v["context"]["estimated"], 4_800);
        assert_eq!(v["context"]["effective"], 5_000);
        assert_eq!(v["context"]["limit"], 200_000);
        assert_eq!(v["context"]["source"], "observed");
        assert_eq!(v["context"]["revision"], 7);
        assert_eq!(v["context"]["folds"], 1);
        assert_eq!(v["context"]["saved_chars"], 2_000);
        assert_eq!(v["context"]["summary_chars"], 300);

        let f1 = &v["folds"][0];
        assert_eq!(f1["id"], 1);
        assert_eq!(f1["ref"], "f1");
        assert_eq!(f1["range"], "m00001..m00005");
        assert_eq!(f1["active"], true);
        assert_eq!(f1["kind"], "model");
        assert!(f1["parent"].is_null());
        assert_eq!(f1["children"][0], 2);
        assert!(f1["summary_tokens"].as_u64().unwrap() > 0);

        let f2 = &v["folds"][1];
        assert_eq!(f2["active"], false);
        assert_eq!(f2["parent"], 1);
        assert_eq!(f2["children"].as_array().unwrap().len(), 0);

        assert_eq!(v["session"]["turns"], 4);
        assert_eq!(v["last_fold"], 2);
        assert!(v.get("ignored").is_none(), "{out}");
    }

    // -- verify_summary_refs -------------------------------------------------

    #[test]
    fn verify_summary_refs_rewrites_unresolvable_tokens() {
        let summary = "m00001 grew, then m00099 (bad) and m00040..m00042; am1 is not a ref.";
        // Only indices 0 and 39..=41 resolve.
        let resolve = |idx: usize| idx == 0 || (39..=41).contains(&idx);
        let out = verify_summary_refs(summary, (0, 41), &resolve, false).unwrap();
        assert!(out.contains("m00001 grew"), "{out}");
        assert!(out.contains("[unverified: m00099]"), "{out}");
        assert!(out.contains("m00040..m00042"), "{out}");
        assert!(out.contains("am1 is not a ref"), "must not rewrite am1: {out}");

        // Resolvable refs are untouched and strict mode passes.
        let ok = verify_summary_refs("m00001 and m00040", (0, 41), &resolve, true).unwrap();
        assert_eq!(ok, "m00001 and m00040");

        // Unresolvable refs fail in strict mode, naming the token.
        let err = verify_summary_refs("m00001 and m00099", (0, 41), &resolve, true).unwrap_err();
        assert!(err.contains("m00099"), "{err}");
        assert!(err.contains("m00001..m00042"), "{err}");

        // Out-of-range ref (higher than any message) is also unverified.
        let empty = |_idx: usize| false;
        let out = verify_summary_refs("see m00007", (0, 3), &empty, false).unwrap();
        assert_eq!(out, "see [unverified: m00007]");
        // Literal "m" or long digit runs are left alone.
        let passthrough = verify_summary_refs("mode m read 1000m1 m1234567", (0, 3), &empty, false).unwrap();
        assert_eq!(passthrough, "mode m read 1000m1 m1234567");
    }
}
