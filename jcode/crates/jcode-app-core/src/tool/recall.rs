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

/// Legacy `session_search` filter keys accepted alongside `scope=past|all`.
pub const PAST_FILTER_KEYS: &[&str] = &[
    "working_dir",
    "include_current",
    "include_system",
    "max_per_session",
    "provider",
    "model",
    "after",
    "before",
    "saved",
    "debug",
    "canary",
    "source",
    "include_external",
    "context_before",
    "context_after",
    "max_scan_sessions",
    "exhaustive",
    "filters",
];

/// Tool description for the model. First sentence is 11 tokens.
pub const DESCRIPTION: &str = "\
Recall original transcript messages, search the session, or inspect fold state. \
Actions: read (default when refs or turns are given) returns originals verbatim within a token budget; \
search (query) ranks content blocks; status (no args) returns the context meter, folds tree, pins, candidates and boundary. \
Refs: mNNNNN is 1-based, ranges are inclusive (m00040..m00092), f12 reads a fold's source messages (and the summary text itself when a consolidation superseded that fold), sess_<id>:mNNNNN reads a message from another session. \
[context-ref: mNNNNN] tags printed in the transcript jump straight to recall(read, refs=[\"m00040\"]). \
read: budget_tokens default 4000, max 12000; output ceiling 50000 bytes; paging via cursor/next_cursor; clipped blocks say content_incomplete and n_chars, and a fold summary is never substituted for an original. \
search: BM25-lite OR ranking over content blocks including tool args and reasoning; limit default 10, max 50; scope=current, or past/all over past sessions (include_current false for past); region=all|folded|active, role=user|assistant (metadata allowed for past); regex is safe-checked and falls back to keywords. \
Prefer read when you know the ref; search first, then read the winning ref verbatim. \
Legacy conversation_search and session_search fields (query, filters, turns{start,end} zero-based end-exclusive, stats=true, limit, role, context_before/after, include_tools, include_current, include_system, source, max_per_session, working_dir, provider, model, after, before) are accepted; unused or unknown fields are echoed under ignored. \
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
    /// Cross-session ref `sess_<id>:mNNNNN`, read from the past-session store.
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
    /// Legacy `session_search`-compatible filters, populated for scope past|all.
    pub past: Map<String, Value>,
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
    /// Current session id, used to exclude itself from scope=past searches.
    pub session_id: &'a str,
    /// Default `read` budget in tokens when the caller omits `budget_tokens`.
    /// Comes from `[compaction] recall_read_budget_tokens`.
    pub read_budget_tokens: usize,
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
            session_id: "",
            read_budget_tokens: READ_BUDGET_DEFAULT,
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

    pub fn with_session_id(mut self, session_id: &'a str) -> Self {
        self.session_id = session_id;
        self
    }

    /// Default `read` budget when the caller omits `budget_tokens`.
    pub fn with_read_budget(mut self, tokens: usize) -> Self {
        self.read_budget_tokens = tokens;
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

    let scope = take_string(map, "scope")?
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "current".to_string());
    if !matches!(scope.as_str(), "current" | "past" | "all") {
        return Err(format!(
            "`scope` must be current, past, or all; got \"{scope}\""
        ));
    }
    if action == RecallAction::Status && scope != "current" {
        return Err(format!(
            "status reports the current session only; scope={scope} applies to search (and cross-session reads)"
        ));
    }

    // Which keys the selected action consumes; everything else is echoed.
    let mut consumed: Vec<&str> = vec!["action", "scope"];
    match action {
        RecallAction::Status => consumed.push("stats"),
        RecallAction::Search => {
            consumed.extend(["query", "regex", "role", "limit", "cursor", "include_tools"]);
            if scope == "current" {
                consumed.push("region");
            } else {
                consumed.extend(PAST_FILTER_KEYS);
            }
        }
        RecallAction::Read => consumed.extend(["refs", "turns", "budget_tokens", "cursor"]),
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
        past: Map::new(),
        ignored: Map::new(),
    };

    match action {
        RecallAction::Status => {}
        RecallAction::Search => {
            parsed.query = take_string(map, "query")?;
            parsed.regex = take_bool(map, "regex")?.unwrap_or(false);
            if parsed.scope == "current" {
                parsed.region = take_string(map, "region")?
                    .map(|s| s.trim().to_ascii_lowercase())
                    .unwrap_or_else(|| "all".to_string());
                if !matches!(parsed.region.as_str(), "all" | "folded" | "active") {
                    return Err(format!(
                        "`region` must be all, folded, or active; got \"{}\"",
                        parsed.region
                    ));
                }
            }
            parsed.role = take_string(map, "role")?
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty());
            if let Some(role) = &parsed.role {
                let ok = if parsed.scope == "current" {
                    matches!(role.as_str(), "user" | "assistant")
                } else {
                    matches!(role.as_str(), "all" | "user" | "assistant" | "metadata")
                };
                if !ok {
                    return Err(if parsed.scope == "current" {
                        format!("`role` must be user or assistant; got \"{role}\"")
                    } else {
                        format!(
                            "`role` must be one of all, user, assistant, or metadata; got \"{role}\""
                        )
                    });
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
            parsed.include_tools = take_bool(map, "include_tools")?
                .unwrap_or(parsed.scope == "current");
            parsed.cursor = take_string(map, "cursor")?;

            if parsed.scope != "current" {
                // Collect every legacy session_search filter for the backend.
                for key in PAST_FILTER_KEYS {
                    if *key == "filters" {
                        continue;
                    }
                    if let Some(value) = map.get(*key) {
                        parsed.past.insert((*key).to_string(), value.clone());
                    }
                }
                if let Some(role) = &parsed.role {
                    parsed.past.insert("role".to_string(), json!(role));
                } else if !map.get("role").map(|v| v.is_null()).unwrap_or(true) {
                    parsed.past
                        .insert("role".to_string(), Value::String("all".to_string()));
                }
                parsed
                    .past
                    .insert("limit".to_string(), json!(parsed.limit as i64));
                parsed.past.insert(
                    "include_tools".to_string(),
                    Value::Bool(parsed.include_tools),
                );
                if !parsed.past.contains_key("include_current") {
                    parsed
                        .past
                        .insert("include_current".to_string(), json!(parsed.scope == "all"));
                }
                if let Some(Value::Object(filters)) = map.get("filters") {
                    for (key, value) in filters {
                        if key == "query" {
                            continue;
                        }
                        if PAST_FILTER_KEYS.contains(&key.as_str())
                            || matches!(key.as_str(), "role" | "limit" | "include_tools")
                        {
                            parsed.past.entry(key.clone()).or_insert_with(|| value.clone());
                        }
                    }
                }
            }
        }
        RecallAction::Read => {
            parsed.refs = parse_refs(map.get("refs"))?;
            parsed.turns = parse_turns(map.get("turns"))?;
            if !parsed.refs.is_empty() && parsed.turns.is_some() {
                // refs win; keep legacy turns visible under ignored.
                if let Some(value) = map.get("turns") {
                    parsed.ignored.insert("turns".to_string(), value.clone());
                }
                parsed.turns = None;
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
                // A superseded fold reads back its own summary text instead of
                // its originals: the summary is what the consolidation replaced.
                if fold.active {
                    for idx in fold.start..=hi {
                        push(idx, &mut indices, &mut seen);
                    }
                }
            }
            RefItem::FoldRange(start, end) => {
                let mut any = false;
                for id in *start..=*end {
                    if let Some(fold) = view.folds.iter().find(|f| f.id == id) {
                        any = true;
                        if fold.active && fold.start < len {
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
            RefItem::CrossSession { .. } => {
                // Loaded from the past-session store by read_action.
                labels.push(item.render());
            }
        }
    }
    Ok((indices, labels.join(", ")))
}

struct ReadBlock {
    /// 0-based local message index; `usize::MAX` for cross-session blocks.
    idx: usize,
    /// Ref used for `next_cursor` (local `mNNNNN` or `sess_<id>:mNNNNN`).
    ref_str: String,
    header: String,
    body: String,
}

/// One read block per superseded fold named by `refs`: the summary that fold
/// wrote, which a later consolidation replaced but which is not stored in the
/// transcript anymore.
fn superseded_fold_blocks(view: &RecallView<'_>, refs: &[RefItem]) -> Vec<ReadBlock> {
    let mut ids: Vec<u64> = Vec::new();
    for item in refs {
        match item {
            RefItem::Fold(id) => ids.push(*id),
            RefItem::FoldRange(start, end) => ids.extend(*start..=*end),
            _ => {}
        }
    }
    let mut blocks = Vec::new();
    for id in ids {
        let Some(fold) = view.folds.iter().find(|f| f.id == id && !f.active) else {
            continue;
        };
        let replacement = fold
            .superseded_by
            .map(|parent| format!("superseded by f{parent}"))
            .unwrap_or_else(|| "superseded".to_string());
        blocks.push(ReadBlock {
            idx: fold.start,
            ref_str: format!("f{id}"),
            header: format!(
                "f{id} summary ({replacement}; range {}..{})",
                message_ref(fold.start),
                message_ref(fold.end)
            ),
            body: fold.summary.clone(),
        });
    }
    blocks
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
                ref_str: message_ref(idx),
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
    let ignored_note_text = ignored_note(&parsed.ignored);
    let has_cross = parsed
        .refs
        .iter()
        .any(|r| matches!(r, RefItem::CrossSession { .. }));
    if len == 0 && !has_cross {
        return Ok(format!(
            "{context}\n[read: transcript is empty; no messages to read]\n[end of range]"
        ));
    }
    let (indices, label) = resolve_refs(view, &parsed.refs)?;
    let mut blocks = build_read_blocks(view, &indices);
    for block in superseded_fold_blocks(view, &parsed.refs) {
        blocks.push(block);
    }
    blocks.sort_by_key(|block| block.idx);

    let mut cross_loaded: std::collections::HashMap<String, Result<Vec<Message>, String>> =
        std::collections::HashMap::new();
    for item in &parsed.refs {
        if let RefItem::CrossSession { session, message } = item {
            let loaded = cross_loaded.entry(session.clone()).or_insert_with(|| {
                if !view.session_id.is_empty() && session == view.session_id {
                    Ok(view.messages.to_vec())
                } else {
                    super::session_search::load_past_session(session)
                }
            });
            let messages = match loaded {
                Ok(messages) => messages,
                Err(err) => {
                    return Err(format!("ref {} cannot be read: {err}", item.render()));
                }
            };
            if *message >= messages.len() {
                let legal = if messages.is_empty() {
                    "none".to_string()
                } else {
                    format!(
                        "sess_{}:m00001..sess_{}:{}",
                        session,
                        session,
                        message_ref(messages.len() - 1)
                    )
                };
                return Err(format!(
                    "ref {} does not exist: session {} has {} messages (legal {legal})",
                    item.render(),
                    session,
                    messages.len()
                ));
            }
            let msg = &messages[*message];
            let role = role_str(&msg.role);
            for block in msg.content.iter() {
                blocks.push(ReadBlock {
                    idx: usize::MAX,
                    ref_str: item.render(),
                    header: format!("{} {role} {}", item.render(), block_kind(block)),
                    body: block_text(block),
                });
            }
        }
    }
    if blocks.is_empty() {
        return Ok(format!(
            "{context}\n[read: requested refs contain no content blocks; {label}]\n[end of range]"
        ));
    }

    let total_chars: usize = blocks
        .iter()
        .map(|b| b.header.chars().count() + b.body.chars().count() + 2)
        .sum();
    let budget_chars = parsed.budget_tokens.saturating_mul(CHARS_PER_TOKEN);
    let total_tokens = total_chars.div_ceil(CHARS_PER_TOKEN).max(1);
    let pages = total_tokens.div_ceil(parsed.budget_tokens).max(1);

    // Reserve room for the header, notice, ignored note and markers so the
    // final response never exceeds the byte ceiling.
    let reserve = context.len()
        + ignored_note_text.as_ref().map(String::len).unwrap_or(0)
        + 1024;
    let byte_budget = RECALL_OUTPUT_BYTES.saturating_sub(reserve);

    let local_last_idx = blocks
        .iter()
        .filter(|b| b.idx != usize::MAX)
        .map(|b| b.idx)
        .max();
    let local_first_idx = blocks
        .iter()
        .filter(|b| b.idx != usize::MAX)
        .map(|b| b.idx)
        .min();

    let mut start_block = 0usize;
    let mut notice: Option<String> = None;
    if let Some(cursor) = &parsed.cursor {
        let mut idx = parse_cursor(cursor)?;
        if idx >= len && idx < usize::MAX && local_last_idx.is_some() {
            notice = Some(format!(
                "cursor {} is past the end ({}); showing the last page instead",
                message_ref(idx),
                legal_bounds_note(view)
            ));
            idx = len - 1;
        }
        if let Some(first) = local_first_idx {
            if idx < first {
                notice = Some(format!(
                    "cursor {} is before the requested range (legal: {}); showing {} instead",
                    message_ref(idx),
                    label,
                    message_ref(first)
                ));
                start_block = 0;
            } else {
                start_block = blocks.partition_point(|b| b.idx < idx);
                if start_block >= blocks.len() && local_last_idx.is_some() {
                    notice = Some(format!(
                        "cursor {} is past the requested range (legal: {}); showing the last block instead",
                        message_ref(idx),
                        label
                    ));
                    start_block = blocks.len() - 1;
                }
            }
        }
    }

    let chars_before: usize = blocks[..start_block]
        .iter()
        .map(|b| b.header.chars().count() + b.body.chars().count() + 2)
        .sum();
    let part = (chars_before / budget_chars.max(1) + 1).min(pages);

    let mut used = 0usize;
    let mut used_bytes = 0usize;
    let mut out_blocks: Vec<String> = Vec::new();
    let mut next_ref: Option<String> = None;
    let mut emitted_any = false;
    let mut i = start_block;
    while i < blocks.len() {
        let block = &blocks[i];
        let rendered = format!("{}\n{}", block.header, block.body);
        let cost = rendered.chars().count() + 2;
        if used + cost <= budget_chars && used_bytes + rendered.len() + 2 <= byte_budget {
            used += cost;
            used_bytes += rendered.len() + 2;
            out_blocks.push(rendered);
            emitted_any = true;
            i += 1;
            continue;
        }
        let remaining = budget_chars.saturating_sub(used);
        let remaining_bytes = byte_budget.saturating_sub(used_bytes);
        if remaining >= READ_MIN_CLIP_CHARS
            || remaining_bytes >= READ_MIN_CLIP_CHARS
            || !emitted_any
        {
            let header_cost = block.header.chars().count() + 1;
            let body_budget = remaining
                .saturating_sub(header_cost)
                .max(READ_MIN_CLIP_CHARS)
                .min(budget_chars.saturating_sub(header_cost).max(READ_MIN_CLIP_CHARS));
            let total_body_chars = block.body.chars().count();
            let mut clipped = truncate_chars(&block.body, body_budget).0;
            // Leave room for the marker inside the byte ceiling.
            let marker_room = remaining_bytes.saturating_sub(256);
            if clipped.len() > marker_room && marker_room > 0 {
                clipped = clip_at_bytes(&clipped, marker_room);
            }
            let n = clipped.chars().count();
            if n < total_body_chars {
                let ref_str = block.ref_str.clone();
                out_blocks.push(format!(
                    "{}\n{clipped}\n[clipped at {n} of {total_body_chars} chars; content_incomplete: true; n_chars={total_body_chars}; next_cursor={ref_str}; pass the cursor (optionally with a larger budget_tokens) to continue]",
                    block.header
                ));
                next_ref = Some(ref_str);
                i += 1;
            } else {
                // The body fit whole; continue from the next block rather than
                // re-emitting this one on the following page.
                out_blocks.push(format!("{}\n{clipped}", block.header));
                i += 1;
            }
        }
        if next_ref.is_none() && i < blocks.len() {
            next_ref = Some(blocks[i].ref_str.clone());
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
    if let Some(note) = &ignored_note_text {
        out.push_str(note);
        out.push('\n');
    }

    if out.len() > RECALL_OUTPUT_BYTES {
        let cursor = next_ref
            .clone()
            .or_else(|| blocks.last().map(|b| b.ref_str.clone()))
            .unwrap_or_else(|| message_ref(0));
        let fallback = format!(
            "\n[truncated to {RECALL_OUTPUT_BYTES} bytes; content_incomplete: true; next_cursor={cursor}; pass the cursor (optionally with a smaller budget_tokens) to continue]"
        );
        let keep = RECALL_OUTPUT_BYTES.saturating_sub(fallback.len());
        let clipped = clip_at_bytes(&out, keep);
        return Ok(format!("{clipped}{fallback}"));
    }
    Ok(out)
}

/// Dispatch a raw `recall` input against a view.
pub fn execute(input: &Value, view: &RecallView<'_>) -> Result<String, String> {
    let mut parsed = parse_input(input)?;
    if parsed.action == RecallAction::Read && !parsed.budget_tokens_explicit {
        parsed.budget_tokens = view.read_budget_tokens.clamp(1, READ_BUDGET_MAX);
    }
    match parsed.scope.as_str() {
        "current" => match parsed.action {
            RecallAction::Read => read_action(&parsed, view),
            RecallAction::Search => search_action(&parsed, view),
            RecallAction::Status => status_action(&parsed, view),
        },
        "past" | "all" => match parsed.action {
            RecallAction::Read => read_action(&parsed, view),
            RecallAction::Search => past_search_action(&parsed, view.session_id),
            RecallAction::Status => Err(format!(
                "status reports the current session only; scope={} applies to search (and cross-session reads)",
                parsed.scope
            )),
        },
        other => Err(format!("unknown scope \"{other}\"")),
    }
}

/// Dispatch a `scope=past|all` search against the session store. Call from a
/// blocking context (`spawn_blocking`) because it reads session files.
pub fn execute_past_search(input: &Value, current_session_id: &str) -> Result<String, String> {
    let parsed = parse_input(input)?;
    if parsed.scope == "current" {
        return Err("execute_past_search requires scope=past or scope=all".to_string());
    }
    match parsed.action {
        RecallAction::Search => past_search_action(&parsed, current_session_id),
        RecallAction::Status => Err(format!(
            "status reports the current session only; scope={} applies to search (and cross-session reads)",
            parsed.scope
        )),
        RecallAction::Read => Err(
            "scope=past reads use cross-session refs (sess_<id>:mNNNNN) with scope=current".to_string(),
        ),
    }
}

/// Rewrite a legacy tool call (`session_search`, `conversation_search`) into
/// the equivalent recall input. Unknown tools are returned unchanged.
pub fn shim_legacy_tool_input(tool_name: &str, input: Value) -> Value {
    let raw = tool_name
        .strip_prefix("functions.")
        .unwrap_or(tool_name)
        .trim();
    let canonical = jcode_tool_types::resolve_tool_name(raw);
    if canonical != "recall" {
        return input;
    }
    let legacy_search = raw == "session_search";
    let mut map = match input {
        Value::Object(map) => map,
        Value::Null => Map::new(),
        other => return other,
    };
    if let Some(Value::Object(filters)) = map.remove("filters") {
        for (key, value) in filters {
            map.entry(key).or_insert(value);
        }
    }
    if raw == "conversation_search" || legacy_search {
        map.entry("action".to_string())
            .or_insert_with(|| json!("search"));
    }
    if legacy_search {
        map.entry("scope".to_string())
            .or_insert_with(|| json!("past"));
    }
    Value::Object(map)
}

fn past_search_action(parsed: &ParsedRecallInput, current_session_id: &str) -> Result<String, String> {
    let query = parsed
        .query
        .as_deref()
        .map(str::trim)
        .unwrap_or("");
    if query.is_empty() {
        return Err("search requires a non-empty `query`".to_string());
    }
    if parsed.regex {
        return Err(
            "scope=past|all does not support `regex`; drop regex or use scope=current".to_string(),
        );
    }
    let mut params = parsed.past.clone();
    params.insert("query".to_string(), json!(query));
    let report = super::session_search::recall_past_search(params, current_session_id)?;
    let total_known = report.results.len();
    let limit = parsed.limit.clamp(1, SEARCH_LIMIT_MAX);
    let mut offset = 0usize;
    let mut note: Option<String> = None;
    if let Some(cursor) = &parsed.cursor {
        offset = parse_search_cursor(cursor)?;
        if offset >= total_known && total_known > 0 {
            note = Some(format!(
                "cursor {cursor} is past the end ({total_known} hits; legal cursors: o0..o{}); showing the last page",
                total_known - 1
            ));
            offset = total_known.saturating_sub(limit);
        } else if offset > total_known {
            offset = total_known;
        }
    }
    let page: Vec<_> = report.results.iter().skip(offset).take(limit).collect();
    let returned = page.len();
    let more_results = report.truncated || total_known >= SEARCH_LIMIT_MAX;
    let truncated = offset + returned < total_known || (more_results && returned > 0);
    let next_cursor = if truncated && returned > 0 {
        Some(format!("o{}", offset + returned))
    } else {
        None
    };
    if total_known == 0 && note.is_none() {
        note = Some("no past-session hits for this query".to_string());
    }
    let hits: Vec<Value> = page
        .iter()
        .map(|result| {
            let ref_str = match result.message_index {
                Some(index) => format!("sess_{}:{}", result.session_id, message_ref(index)),
                None => format!("sess_{}", result.session_id),
            };
            json!({
                "ref": ref_str,
                "session": result.session_id,
                "source": result.source,
                "title": result.title,
                "short_name": result.short_name,
                "session_id": result.message_id,
                "role": result.role,
                "kind": if result.message_index.is_some() { "message" } else { "metadata" },
                "score": (result.score * 10_000.0).round() / 10_000.0,
                "snippet": result.snippet,
                "matched_terms": result.matched_terms,
                "exact_match": result.exact_match,
                "fold": Value::Null,
                "n_chars": Value::Null,
                "content_incomplete": Value::Null,
            })
        })
        .collect();
    let mut out = json!({
        "context": format!("[context scope={}; sessions scanned={}; external sessions scanned={}]", parsed.scope, report.scanned_jcode_sessions, report.scanned_external_sessions),
        "query": query,
        "scope": parsed.scope,
        "region": "all",
        "total": total_known,
        "returned": returned,
        "truncated": truncated,
        "next_cursor": next_cursor,
        "hits": hits,
    });
    if report.read_errors > 0 || report.parse_errors > 0 {
        out["backend_errors"] = json!({
            "read_errors": report.read_errors,
            "parse_errors": report.parse_errors,
        });
    }
    if let Some(note) = &note {
        out["note"] = json!(note);
    }
    if !parsed.ignored.is_empty() {
        out["ignored"] = Value::Object(parsed.ignored.clone());
    }
    serde_json::to_string_pretty(&out).map_err(|e| format!("failed to serialize search results: {e}"))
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

impl SearchIndex {
    /// Index every content block in the view (all roles, tool blocks included).
    /// Role, `include_tools` and `region` filters are applied per query.
    pub fn build(view: &RecallView<'_>) -> Self {
        let mut docs = Vec::new();
        for (msg_idx, msg) in view.messages.iter().enumerate() {
            let role = role_str(&msg.role);
            let fold = fold_covering(view, msg_idx);
            let active = !view
                .folds
                .iter()
                .any(|f| f.active && f.start <= msg_idx && msg_idx <= f.end);
            for (block_idx, block) in msg.content.iter().enumerate() {
                let kind = block_kind(block);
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
        Self { docs }
    }

    pub fn len(&self) -> usize {
        self.docs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.docs.is_empty()
    }
}

/// Reusable in-memory search index over a view's content blocks.
///
/// Build once from the view and cache it keyed by the snapshot revision in the
/// owning manager; pass it to [`search_action_with_index`] so repeat searches do
/// not re-tokenize the transcript.
pub struct SearchIndex {
    docs: Vec<SearchDoc>,
}

struct DocFilter<'a> {
    role: Option<&'a str>,
    include_tools: bool,
    region: &'a str,
}

impl DocFilter<'_> {
    fn allows(&self, doc: &SearchDoc) -> bool {
        if let Some(want) = self.role {
            if want != doc.role {
                return false;
            }
        }
        if !self.include_tools && matches!(doc.kind, "tool_use" | "tool_result") {
            return false;
        }
        region_matches(doc, self.region)
    }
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
    search_action_with_index(parsed, view, None)
}

/// Search with an optional prebuilt [`SearchIndex`] (cache it by revision).
pub fn search_action_with_index(
    parsed: &ParsedRecallInput,
    view: &RecallView<'_>,
    index: Option<&SearchIndex>,
) -> Result<String, String> {
    let query = parsed
        .query
        .as_deref()
        .map(str::trim)
        .unwrap_or("");
    if query.is_empty() {
        return Err("search requires a non-empty `query`".to_string());
    }
    let owned_index;
    let index = match index {
        Some(index) => index,
        None => {
            owned_index = SearchIndex::build(view);
            &owned_index
        }
    };
    let docs = &index.docs;
    let filter = DocFilter {
        role: parsed.role.as_deref(),
        include_tools: parsed.include_tools,
        region: &parsed.region,
    };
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
                    if !filter.allows(doc) {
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
                ranked = bm25_rank(docs, &kw, &filter);
            }
        }
    } else {
        ranked = bm25_rank(docs, &terms, &filter);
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
    if !parsed.regex && !terms.is_empty() {
        let present = terms
            .iter()
            .filter(|t| docs.iter().filter(|d| filter.allows(d)).any(|d| d.tf.contains_key(*t)))
            .count();
        let all_present = present == terms.len();
        let matched_in = |doc: &SearchDoc| terms.iter().filter(|t| doc.tf.contains_key(*t)).count();
        let best_any = docs
            .iter()
            .enumerate()
            .filter(|(_, doc)| filter.allows(doc))
            .max_by(|(ai, a), (bi, b)| {
                matched_in(a)
                    .cmp(&matched_in(b))
                    .then_with(|| b.msg_idx.cmp(&a.msg_idx))
                    .then_with(|| b.block_idx.cmp(&a.block_idx))
                    .then_with(|| bi.cmp(ai))
            });
        if total == 0 {
            if all_present {
                if let Some((_, best)) = best_any {
                    note = Some(format!(
                        "all {} query terms occur in the transcript, but no single block matched; best ref={} (matched {}/{} terms); read it or try a shorter query",
                        terms.len(),
                        message_ref(best.msg_idx),
                        matched_in(best),
                        terms.len()
                    ));
                }
            } else if present > 0 {
                note = Some(format!(
                    "only {present}/{} query terms occur in the transcript; try a shorter query",
                    terms.len()
                ));
            }
        } else if total_matching_terms > 1 {
            let best_doc = &docs[ranked[0].1];
            let matched = matched_in(best_doc);
            if matched < terms.len() {
                let best_ref = message_ref(best_doc.msg_idx);
                note = Some(if all_present {
                    format!(
                        "weak match: all {} query terms occur somewhere in the transcript, but the best hit {best_ref} matched only {matched}/{}; best ref={best_ref}",
                        terms.len(),
                        terms.len()
                    )
                } else {
                    format!(
                        "weak match: only {present}/{} query terms occur in the transcript, and the best hit {best_ref} matched {matched}/{}; best ref={best_ref}",
                        terms.len(),
                        terms.len()
                    )
                });
            }
        }
    }

    // Cursor paging (widen-on-empty: past-end cursor returns the last page and
    // reports the legal cursor bounds).
    let limit = parsed.limit.clamp(1, SEARCH_LIMIT_MAX);
    let mut offset = 0usize;
    if let Some(cursor) = &parsed.cursor {
        offset = parse_search_cursor(cursor)?;
        let merge_note = |note: &mut Option<String>, notice: String| {
            *note = Some(match note.take() {
                Some(prev) => format!("{prev}; {notice}"),
                None => notice,
            });
        };
        if offset >= total && total > 0 {
            let clamped = total.saturating_sub(limit);
            merge_note(
                &mut note,
                format!(
                    "cursor {cursor} is past the end ({total} hits; legal cursors: o0..o{}); showing the last page",
                    total - 1
                ),
            );
            offset = clamped;
        } else if total == 0 {
            merge_note(
                &mut note,
                format!("cursor {cursor} ignored because there are no hits (legal cursor: o0)"),
            );
            offset = 0;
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
    filter: &DocFilter<'_>,
) -> Vec<(f64, usize, Option<usize>)> {
    let allowed: Vec<usize> = docs
        .iter()
        .enumerate()
        .filter(|(_, d)| filter.allows(d))
        .map(|(i, _)| i)
        .collect();
    if terms.is_empty() || allowed.is_empty() {
        return Vec::new();
    }
    let n = allowed.len() as f64;
    let avgdl = allowed.iter().map(|&i| docs[i].len).sum::<usize>() as f64 / n;
    let mut df: std::collections::HashMap<&str, u32> = std::collections::HashMap::new();
    for term in terms {
        let count = allowed
            .iter()
            .filter(|&&i| docs[i].tf.contains_key(term))
            .count() as u32;
        df.insert(term.as_str(), count);
    }
    let mut ranked = Vec::new();
    for di in allowed {
        let doc = &docs[di];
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
            let mut entry = json!({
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
            });
            // A superseded fold's summary is not in the transcript anymore, so
            // status carries its text; read it back with `recall(refs=["f12"])`.
            if !f.active {
                entry["summary"] = Value::String(f.summary.clone());
            }
            entry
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
                let idx = num.saturating_sub(1);
                let lo = range.0.min(range.1);
                let hi = range.0.max(range.1);
                let in_range = num >= 1 && idx >= lo && idx <= hi;
                if in_range && resolve(idx) {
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
            ..Default::default()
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
        assert!(out.contains("content_incomplete: true"), "{out}");
        assert!(out.contains("n_chars=5000"), "{out}");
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
    fn read_superseded_fold_returns_its_summary_text() {
        // A consolidation replaces the child summaries; the fold ref still has
        // to return the text that fold wrote, not the messages under it.
        let msgs = transcript(6, 60);
        let mut child = fold(12, 1, 2);
        child.active = false;
        child.superseded_by = Some(13);
        child.summary = "Kept: the sweep gate skips prose ranges in crates/jcode-base/src/compaction/sweep.rs:276.".to_string();
        let mut parent = fold(13, 0, 3);
        parent.superseded_by = None;
        parent.summary = "Merged summary of f12 and f11.".to_string();
        let folds = vec![child, parent];
        let view = RecallView::new(&msgs, &folds);

        let read = execute(&json!({"refs": ["f12"]}), &view).unwrap();
        assert!(read.contains("f12 summary (superseded by f13"), "{read}");
        assert!(
            read.contains("sweep.rs:276"),
            "the superseded summary text must be returned: {read}"
        );
        // The originals of that range are not replayed in its place.
        assert!(!read.contains("message 1"), "{read}");

        let status = execute(&json!({"action": "status"}), &view).unwrap();
        let parsed: Value = serde_json::from_str(&status).unwrap();
        let folds = parsed["folds"].as_array().unwrap();
        let child = folds.iter().find(|f| f["id"] == 12).unwrap();
        assert_eq!(child["active"], false);
        assert!(
            child["summary"].as_str().unwrap().contains("sweep.rs:276"),
            "status carries the superseded summary: {child}"
        );
        let parent = folds.iter().find(|f| f["id"] == 13).unwrap();
        assert!(parent["summary"].is_null(), "active folds stay out of status");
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

    fn with_temp_home<T>(f: impl FnOnce(&std::path::Path) -> T) -> T {
        let _guard = crate::storage::lock_test_env();
        let temp = tempfile::TempDir::new().expect("create temp dir");
        let previous_home = std::env::var("JCODE_HOME").ok();
        crate::env::set_var("JCODE_HOME", temp.path());
        std::fs::create_dir_all(temp.path().join("sessions")).expect("create sessions dir");
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(temp.path())));
        if let Some(previous_home) = previous_home {
            crate::env::set_var("JCODE_HOME", previous_home);
        } else {
            crate::env::remove_var("JCODE_HOME");
        }
        result.unwrap_or_else(|payload| std::panic::resume_unwind(payload))
    }

    fn save_past_session(id: &str, messages: Vec<(crate::message::Role, String)>) {
        let mut session = crate::session::Session::create_with_id(id.to_string(), None, None);
        session.short_name = Some(format!("short-{id}"));
        for (role, body) in messages {
            session.add_message(
                role,
                vec![crate::message::ContentBlock::Text {
                    text: body,
                    cache_control: None,
                }],
            );
        }
        session.save().expect("save past session");
    }

    #[test]
    fn read_cross_session_ref_loads_past_session() {
        with_temp_home(|_home| {
            save_past_session(
                "past-alpha",
                vec![
                    (crate::message::Role::Assistant, "alpha target line".to_string()),
                    (crate::message::Role::User, "second past note".to_string()),
                ],
            );
            let msgs = transcript(2, 40);
            let view = RecallView::new(&msgs, &[]).with_session_id("current-session");
            let out = execute(
                &json!({"refs": ["sess_past-alpha:m00001"]}),
                &view,
            )
            .unwrap();
            assert!(out.contains("sess_past-alpha:m00001"), "{out}");
            assert!(out.contains("alpha target line"), "{out}");
            assert!(out.contains("[context "), "{out}");

            let err = execute(
                &json!({"refs": ["sess_past-alpha:m00099"]}),
                &view,
            )
            .unwrap_err();
            assert!(err.contains("sess_past-alpha:m00099"), "{err}");
            assert!(err.contains("does not exist"), "{err}");
            assert!(err.contains("legal"), "{err}");

            let err = execute(&json!({"refs": ["sess_missing:m00001"]}), &view).unwrap_err();
            assert!(err.contains("sess_missing:m00001"), "{err}");
            assert!(err.contains("cannot be read") || err.contains("does not exist"), "{err}");
        });
    }

    #[test]
    fn past_scope_search_returns_cross_session_refs_and_filters() {
        with_temp_home(|_home| {
            save_past_session(
                "past-beta",
                vec![(
                    crate::message::Role::Assistant,
                    "deploy failed with error code 42 on prod".to_string(),
                )],
            );
            let out = execute_past_search(
                &json!({"query": "deploy failed error code 42", "scope": "past", "limit": 5}),
                "current-session",
            )
            .unwrap();
            let v: Value = serde_json::from_str(&out).unwrap();
            assert_eq!(v["scope"], "past");
            assert_eq!(v["returned"], 1, "{v}");
            assert_eq!(v["hits"][0]["ref"], "sess_past-beta:m00001", "{v}");
            assert_eq!(v["hits"][0]["kind"], "message", "{v}");
            assert_eq!(v["next_cursor"], Value::Null, "{v}");

            // include_current defaults to false for scope=past.
            let excluded = execute_past_search(
                &json!({"query": "deploy failed error code 42", "scope": "past"}),
                "past-beta",
            )
            .unwrap();
            let v: Value = serde_json::from_str(&excluded).unwrap();
            assert_eq!(v["total"], 0, "{v}");
            assert!(v["note"].as_str().unwrap().contains("no past-session hits"), "{v}");

            // scope=all includes the current session by default.
            let included = execute_past_search(
                &json!({"query": "deploy failed error code 42", "scope": "all"}),
                "past-beta",
            )
            .unwrap();
            let v: Value = serde_json::from_str(&included).unwrap();
            assert!(v["total"].as_u64().unwrap() >= 1, "{v}");

            // status and regex are rejected on past scope.
            let err = execute(
                &json!({"action": "status", "scope": "past"}),
                &RecallView::new(&[], &[]),
            )
            .unwrap_err();
            assert!(err.contains("current session only"), "{err}");
            let err = execute_past_search(
                &json!({"query": "d.*", "scope": "past", "regex": true}),
                "current-session",
            )
            .unwrap_err();
            assert!(err.contains("does not support `regex`"), "{err}");
        });
    }

    #[test]
    fn shim_legacy_tool_input_maps_session_search_fields() {
        let out = shim_legacy_tool_input(
            "session_search",
            json!({
                "query": "needle",
                "filters": {"limit": 3, "source": "claude"},
                "limit": 7,
                "include_current": true
            }),
        );
        assert_eq!(out["action"], "search");
        assert_eq!(out["scope"], "past");
        assert_eq!(out["limit"], 7);
        assert_eq!(out["source"], "claude");
        assert_eq!(out["include_current"], true);
        assert!(out.get("filters").is_none(), "{out}");

        let out = shim_legacy_tool_input("conversation_search", json!({"query": "needle"}));
        assert_eq!(out["action"], "search");
        assert!(out.get("scope").is_none(), "conversation_search stays current-scope: {out}");

        let plain = shim_legacy_tool_input("recall", json!({"query": "needle"}));
        assert!(plain.get("action").is_none());
        assert!(plain.get("scope").is_none());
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
        // A ref the resolver accepts but that lies outside the folded range is caught.
        let out_range = |idx: usize| (39..=41).contains(&idx);
        let out = verify_summary_refs("see m00040", (0, 3), &out_range, false).unwrap();
        assert_eq!(out, "see [unverified: m00040]");
        let err = verify_summary_refs("see m00040", (0, 3), &out_range, true).unwrap_err();
        assert!(err.contains("m00040"), "{err}");
        assert!(err.contains("m00001..m00004"), "{err}");
        // Literal "m" or long digit runs are left alone.
        let passthrough = verify_summary_refs("mode m read 1000m1 m1234567", (0, 3), &empty, false).unwrap();
        assert_eq!(passthrough, "mode m read 1000m1 m1234567");
    }

    fn fixture_block(block: &Value, idx: usize) -> ContentBlock {
        match block["kind"].as_str().unwrap_or("text") {
            "reasoning" => ContentBlock::Reasoning {
                text: block["text"].as_str().unwrap_or("").to_string(),
            },
            "tool_use" => ContentBlock::ToolUse {
                id: format!("call-{idx}"),
                name: block["name"].as_str().unwrap_or("tool").to_string(),
                input: block["input"].clone(),
                thought_signature: None,
            },
            "tool_result" => ContentBlock::ToolResult {
                tool_use_id: format!("call-{idx}"),
                content: block["text"].as_str().unwrap_or("").to_string(),
                is_error: None,
            },
            _ => ContentBlock::Text {
                text: block["text"].as_str().unwrap_or("").to_string(),
                cache_control: None,
            },
        }
    }

    fn fixture_messages(raw: &Value) -> Vec<Message> {
        raw.as_array()
            .unwrap()
            .iter()
            .enumerate()
            .map(|(idx, msg)| {
                let role = match msg["role"].as_str().unwrap_or("user") {
                    "assistant" => crate::message::Role::Assistant,
                    _ => crate::message::Role::User,
                };
                let blocks: Vec<ContentBlock> = msg["blocks"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|block| fixture_block(block, idx))
                    .collect();
                Message {
                    role,
                    content: blocks.into(),
                    timestamp: None,
                    tool_duration_ms: None,
                }
            })
            .collect()
    }

    fn fixture_hit_refs(output: &str) -> Vec<String> {
        let v: Value = serde_json::from_str(output).expect("search returns JSON");
        v["hits"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|hit| hit["ref"].as_str().map(str::to_string))
            .collect()
    }

    /// Plan 8.8: hand-scored retrieval fixture. Top-5 accuracy per category and
    /// overall must stay at or above 90%.
    #[test]
    fn eval_fixture_top5_accuracy() {
        with_temp_home(|_home| {
            let fx: Value =
                serde_json::from_str(include_str!("recall/eval_fixture.json")).unwrap();
            for session in fx["past_sessions"].as_array().unwrap() {
                let id = session["id"].as_str().unwrap();
                let messages: Vec<(crate::message::Role, String)> = session["messages"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|m| {
                        let role = match m["role"].as_str().unwrap_or("user") {
                            "assistant" => crate::message::Role::Assistant,
                            _ => crate::message::Role::User,
                        };
                        (role, m["text"].as_str().unwrap_or("").to_string())
                    })
                    .collect();
                save_past_session(id, messages);
            }
            let msgs = fixture_messages(&fx["messages"]);
            let folds: Vec<ContextFold> = fx["folds"]
                .as_array()
                .unwrap()
                .iter()
                .map(|f| serde_json::from_value(f.clone()).expect("fixture fold parses"))
                .collect();
            let view = RecallView::new(&msgs, &folds);

            let mut total = 0usize;
            let mut passed = 0usize;
            let mut per_category: std::collections::BTreeMap<String, (usize, usize)> =
                std::collections::BTreeMap::new();
            for q in fx["queries"].as_array().unwrap() {
                let query = q["query"].as_str().unwrap();
                let category = q["category"].as_str().unwrap_or("other").to_string();
                let expected: Vec<String> = q["expected"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect();
                let output = if q["scope"].as_str() == Some("past") {
                    execute_past_search(
                        &json!({"query": query, "scope": "past", "limit": 10}),
                        "current-session",
                    )
                } else {
                    execute(&json!({"action": "search", "query": query, "limit": 10}), &view)
                }
                .unwrap_or_else(|e| panic!("query {query:?} failed: {e}"));
                let hits = fixture_hit_refs(&output);
                let top5 = &hits[..hits.len().min(5)];
                let ok = expected.iter().any(|want| top5.contains(want));
                let entry = per_category.entry(category).or_insert((0, 0));
                entry.0 += 1;
                total += 1;
                if ok {
                    entry.1 += 1;
                    passed += 1;
                } else {
                    eprintln!("MISS {query:?} expected {expected:?} got top5 {hits:?}");
                }
            }
            for (category, (count, ok)) in &per_category {
                let rate = *ok as f64 * 100.0 / *count as f64;
                assert!(
                    rate >= 80.0,
                    "category {category} top-5 accuracy {rate:.1}% below 80% ({ok}/{count})"
                );
            }
            let overall = passed as f64 * 100.0 / total as f64;
            assert!(
                overall >= 90.0,
                "eval fixture top-5 accuracy {overall:.1}% below 90% ({passed}/{total}); per-category {per_category:?}"
            );
        });
    }

    /// Performance guards (plan 9.7). Bounds are generous enough for unoptimized
    /// test builds; the point is to catch accidental O(n^2) walks or a disk read
    /// on the runtime path, not to benchmark.
    #[test]
    fn status_and_search_stay_fast_on_a_large_transcript() {
        let msgs = transcript(13_000, 80);
        let folds: Vec<ContextFold> = (0..100)
            .map(|k| fold(k as u64 + 1, k * 100, k * 100 + 60))
            .collect();
        let view = RecallView::new(&msgs, &folds);
        let start = std::time::Instant::now();
        let status = execute(&json!({"action": "status"}), &view).unwrap();
        let status_ms = start.elapsed().as_millis();
        assert!(status.contains("\"boundary\""), "{status}");
        assert!(
            status_ms < 1_500,
            "recall(status) took {status_ms} ms on {} messages",
            msgs.len()
        );
        let start = std::time::Instant::now();
        let search = execute(&json!({"query": "message 12345"}), &view).unwrap();
        let search_ms = start.elapsed().as_millis();
        assert!(search.contains("hits"), "{search}");
        assert!(
            search_ms < 1_500,
            "recall(search) took {search_ms} ms on {} messages",
            msgs.len()
        );
    }

    #[test]
    fn read_output_respects_the_byte_ceiling() {
        let msgs = transcript(40, 4_000);
        let view = RecallView::new(&msgs, &[]);
        let out = execute(&json!({"refs": ["m00001..m00040"], "budget_tokens": 12_000}), &view)
            .unwrap();
        assert!(
            out.len() <= RECALL_OUTPUT_BYTES,
            "read returned {} bytes, over the {} byte ceiling",
            out.len(),
            RECALL_OUTPUT_BYTES
        );
    }

    #[test]
    fn read_default_budget_comes_from_the_configured_knob() {
        let msgs = transcript(6, 400);

        // No budget_tokens argument: the view's configured default applies.
        let configured = RecallView::new(&msgs, &[]).with_read_budget(2_000);
        let out = execute(&json!({"refs": ["m00001..m00006"]}), &configured).unwrap();
        assert!(out.contains("budget 2k tokens"), "{out}");

        // A configured budget above the ceiling clamps to READ_BUDGET_MAX.
        let huge = RecallView::new(&msgs, &[]).with_read_budget(50_000);
        let out = execute(&json!({"refs": ["m00001..m00006"]}), &huge).unwrap();
        assert!(out.contains("budget 12k tokens"), "{out}");

        // A zero configured budget still reads with the smallest legal budget.
        let zero = RecallView::new(&msgs, &[]).with_read_budget(0);
        let out = execute(&json!({"refs": ["m00001"]}), &zero).unwrap();
        assert!(out.contains("[read m00001 part 1/"), "{out}");

        // An explicit budget_tokens still wins over the configured default.
        let out = execute(
            &json!({"refs": ["m00001..m00006"], "budget_tokens": 150}),
            &configured,
        )
        .unwrap();
        assert!(out.contains("budget 0.1k tokens") || out.contains("budget 0.2k tokens"), "{out}");
        assert!(!out.contains("budget 2k tokens"), "{out}");
    }

}
