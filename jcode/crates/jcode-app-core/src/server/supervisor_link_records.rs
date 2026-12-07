//! jcode Rust's halves in the local records store (lane F,
//! `$JCODE_HOME/supervisor/records.db`, the shared records schema of
//! `Polianka.Records.Sql`; the supervisor's `JcodeSupervisor.Records` owns
//! the other halves and checks every row written here before acting on it).
//!
//! Rust writes, as `jcode:<session>`, only its own halves:
//!
//! * a `task` request (state `new`) for a `task.start`, and `cancelled` as
//!   its sender (from any non-final state);
//! * a `schedule` wanted row for a `schedule.create`, and `ending` for a
//!   `schedule.cancel` (open child requests become `cancelled`, their
//!   version kept: only an ending wanted row moves its version).
//!
//! The supervisor (`jcode:supervisor`) owns the rest: it moves task requests
//! forward, writes schedule seen rows and wake requests.
//!
//! Modes (`old | shadow | new`, per kind) are read once per supervisor link,
//! after the hello ([`Store::modes`]): `JCODE_RECORDS_ROLLBACK=1` forces
//! `old`, then the switch record `switch` `<kind>:<host>`, then
//! `JCODE_RECORDS_MODE`, default `old`. A kind is `new` iff the supervisor
//! granted its `records:<kind>` hello cap (it runs that kind from the
//! records); otherwise `new` runs as `shadow`. In `old` nothing
//! is written; in `shadow` rows are written next to the socket messages; in
//! `new` the rows are the messages (the socket carries only a
//! `records.hint`). The connection is opened once per process and kept.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Map, Value};

const FINAL: [&str; 3] = ["done", "failed", "cancelled"];
pub const SUPERVISOR: &str = "jcode:supervisor";

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS records (
  seq INTEGER NOT NULL, kind TEXT NOT NULL, id TEXT NOT NULL, half TEXT NOT NULL,
  topic TEXT, owner TEXT, writer TEXT, version INTEGER NOT NULL, seen_version INTEGER,
  state TEXT, parent TEXT, data TEXT NOT NULL, reason TEXT, deadline_ms INTEGER,
  schema_v INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
  PRIMARY KEY (kind, id, half));
CREATE UNIQUE INDEX IF NOT EXISTS records_seq_ix ON records(seq);
CREATE INDEX IF NOT EXISTS records_topic_seq ON records(topic, seq);
CREATE INDEX IF NOT EXISTS records_parent ON records(parent) WHERE parent IS NOT NULL;
CREATE INDEX IF NOT EXISTS records_open ON records(kind, state) WHERE half = 'request';
CREATE TABLE IF NOT EXISTS records_seq (one INTEGER PRIMARY KEY CHECK (one = 1), seq INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS record_cursors (
  reader TEXT NOT NULL, source TEXT NOT NULL, seq INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
  PRIMARY KEY (reader, source));
";

/// One row of `records` (the columns Rust reads back).
#[derive(Debug, Clone, PartialEq)]
pub struct Row {
    pub kind: String,
    pub id: String,
    pub half: String,
    pub topic: Option<String>,
    pub owner: Option<String>,
    pub writer: Option<String>,
    pub version: i64,
    pub seen_version: Option<i64>,
    pub state: Option<String>,
    pub parent: Option<String>,
    pub data: Value,
    pub reason: Option<String>,
    pub deadline_ms: Option<i64>,
    pub seq: i64,
}

/// What a write did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wrote {
    Written,
    /// Same request/wanted already there, or already final: nothing changed.
    Unchanged,
}

/// A kind's records mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Mode {
    #[default]
    Old,
    Shadow,
    New,
}

impl Mode {
    fn parse(s: &str) -> Option<Self> {
        match s {
            "old" => Some(Self::Old),
            "shadow" => Some(Self::Shadow),
            "new" => Some(Self::New),
            _ => None,
        }
    }

    /// Whether rows are written (`shadow` or `new`).
    pub fn writes(self) -> bool {
        self != Self::Old
    }
}

/// The modes of the two kinds Rust writes, as read at one link's hello.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Modes {
    pub task: Mode,
    pub schedule: Mode,
}

impl Modes {
    pub fn any_writes(self) -> bool {
        self.task.writes() || self.schedule.writes()
    }
}

/// The local store of one jcode home: one connection, kept open.
pub struct Store {
    conn: Mutex<Connection>,
    host: String,
}

impl Store {
    /// Opens the store at `path`. A missing store is created only when the
    /// environment asks for records (`JCODE_RECORDS_MODE` not `old`): with
    /// no store and no switch record the mode is `old`, and `old` must not
    /// leave files behind (`Ok(None)`).
    pub fn open(path: &Path, host: String) -> rusqlite::Result<Option<Self>> {
        if !path.exists() && env_mode() == Mode::Old {
            return Ok(None);
        }
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let conn = Connection::open(path)?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.execute_batch(SCHEMA)?;
        Ok(Some(Self {
            conn: Mutex::new(conn),
            host,
        }))
    }

    fn conn(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The modes on this host, read now, with the caps the supervisor
    /// granted at hello. A kind is `new` iff its `records:<kind>` cap is
    /// granted (the supervisor runs it from the records); otherwise it runs
    /// its own mode with `new` capped to `shadow`. Read once per link (at
    /// connect), never per write.
    pub fn modes(&self, granted: &[String]) -> Modes {
        let conn = self.conn();
        let pick = |kind: &str| {
            let cap = jcode_supervisor_protocol::records_cap(kind);
            match mode_in(&conn, kind, &self.host) {
                // a local rollback still wins
                _ if rollback() => Mode::Old,
                _ if granted.contains(&cap) => Mode::New,
                Mode::New => Mode::Shadow,
                m => m,
            }
        };
        Modes {
            task: pick("task"),
            schedule: pick("schedule"),
        }
    }

    pub fn get(&self, kind: &str, id: &str, half: &str) -> Option<Row> {
        get(&self.conn(), kind, id, half).ok().flatten()
    }

    /// `task` request (`new`) for a `task.start` body.
    pub fn task_requested(&self, req: &super::TaskStartReq) -> Result<Wrote, String> {
        let body = serde_json::to_value(req).map_err(|e| e.to_string())?;
        let mut data = take(
            &body,
            &[
                "session_id",
                "command",
                "timeout_ms",
                "notify",
                "wake",
                "progress",
                "files",
            ],
        );
        data.insert(
            "effect_key".into(),
            Value::String(format!("task:{}", req.task_id)),
        );
        let writer = session_writer(&req.session_id);
        let parent = format!("session_run:{}", req.session_id);
        self.write(|conn, host, now| {
            request(
                conn,
                now,
                &writer,
                Request {
                    kind: "task",
                    id: &req.task_id,
                    topic: host,
                    owner: SUPERVISOR,
                    parent: &parent,
                    data: Value::Object(data),
                    reason: "task.start",
                },
            )
        })
    }

    /// The sender cancels its `task` request (from any non-final state).
    /// `session` is the cancelling session when known; otherwise the
    /// request's own writer, which must be a jcode session (a request the
    /// supervisor backfilled is not Rust's to cancel: `not_sender`).
    pub fn task_cancelled(
        &self,
        task_id: &str,
        session: Option<&str>,
        reason: &str,
    ) -> Result<Wrote, String> {
        self.write(|conn, _host, now| {
            let Some(r) = get(conn, "task", task_id, "request")? else {
                return Err(rejected(format!("not_found: task:{task_id}")));
            };
            let writer = match session {
                Some(sid) => session_writer(sid),
                None => r
                    .writer
                    .clone()
                    .filter(|w| is_session_writer(w))
                    .unwrap_or_default(),
            };
            cancel_request(conn, now, &writer, &r, reason)
        })
    }

    /// Cancels the open `task` requests `session` sent (its close): the
    /// supervisor stops the running ones. Returns the cancelled ids.
    pub fn session_closed(&self, session: &str, reason: &str) -> Result<Vec<String>, String> {
        let writer = session_writer(session);
        let parent = format!("session_run:{session}");
        let mut ids = Vec::new();
        self.write(|conn, _host, now| {
            for r in open_children(conn, &parent)? {
                if r.kind == "task" && r.writer.as_deref() == Some(writer.as_str()) {
                    cancel_request(conn, now, &writer, &r, reason)?;
                    ids.push(r.id);
                }
            }
            Ok(Wrote::Written)
        })?;
        Ok(ids)
    }

    /// `schedule` wanted for a `schedule.create` body. The same data while
    /// active is a no-op; changed data is the next version.
    pub fn schedule_wanted(&self, req: &super::ScheduleCreateReq) -> Result<Wrote, String> {
        let body = serde_json::to_value(req).map_err(|e| e.to_string())?;
        let data = Value::Object(take(
            &body,
            &[
                "session_id",
                "schedule_id",
                "at",
                "every",
                "task",
                "target",
                "priority",
            ],
        ));
        let deadline = req
            .at
            .as_deref()
            .and_then(|at| chrono::DateTime::parse_from_rfc3339(at).ok())
            .map(|at| at.timestamp_millis());
        let writer = session_writer(&req.session_id);
        self.write(|conn, host, now| {
            let cur = get(conn, "schedule", &req.schedule_id, "wanted")?;
            match &cur {
                Some(w) if w.state.as_deref() == Some("ending") => return Ok(Wrote::Unchanged),
                Some(w) if w.state.as_deref() == Some("active") && w.data == data => {
                    return Ok(Wrote::Unchanged);
                }
                Some(w) if w.writer.as_deref() != Some(writer.as_str()) => {
                    return Err(rejected(format!(
                        "not_decider: schedule:{} by {:?}",
                        req.schedule_id, w.writer
                    )));
                }
                _ => {}
            }
            let row = Row {
                kind: "schedule".into(),
                id: req.schedule_id.clone(),
                half: "wanted".into(),
                topic: Some(host.to_string()),
                owner: Some(SUPERVISOR.into()),
                writer: Some(writer.clone()),
                version: cur.as_ref().map_or(0, |w| w.version) + 1,
                seen_version: None,
                state: Some("active".into()),
                parent: None,
                data: data.clone(),
                reason: Some("schedule.create".into()),
                deadline_ms: deadline,
                seq: 0,
            };
            put(conn, now, &row)?;
            Ok(Wrote::Written)
        })
    }

    /// The decider ends its `schedule` wanted (`schedule.cancel`): `ending`
    /// at the next version; open child requests (`parent = schedule:<id>`)
    /// become `cancelled` with their version kept (the contract's `end`).
    /// Only the wanted row's decider (`jcode:<session>` of the session in
    /// its data) may end it, as `schedule_wanted` checks for a rewrite.
    pub fn schedule_ended(&self, schedule_id: &str) -> Result<Wrote, String> {
        self.write(|conn, _host, now| {
            let Some(mut w) = get(conn, "schedule", schedule_id, "wanted")? else {
                return Ok(Wrote::Unchanged);
            };
            if w.state.as_deref() != Some("active") {
                return Ok(Wrote::Unchanged);
            }
            let decider = w
                .data
                .get("session_id")
                .and_then(Value::as_str)
                .map(session_writer);
            if decider.is_none() || w.writer != decider {
                return Err(rejected(format!(
                    "not_decider: schedule:{schedule_id} by {:?}",
                    w.writer
                )));
            }
            w.version += 1;
            w.state = Some("ending".into());
            w.reason = Some("schedule.cancel".into());
            put(conn, now, &w)?;
            let parent = format!("schedule:{schedule_id}");
            for mut c in open_children(conn, &parent)? {
                c.state = Some("cancelled".into());
                c.reason = Some("cancelled: schedule.cancel".into());
                put(conn, now, &c)?;
            }
            Ok(Wrote::Written)
        })
    }

    /// Writes `row` as is (tests stand in for the supervisor with it).
    #[cfg(test)]
    pub(crate) fn put_row(&self, row: &Row) {
        put(&self.conn(), now_ms(), row).expect("put row");
    }

    /// Opens a store at `path` (created) with `task`/`schedule` switched to
    /// `mode` on `host`, for tests.
    #[cfg(test)]
    pub(crate) fn for_test(path: &Path, host: &str, mode: &str) -> Arc<Self> {
        std::fs::write(path, b"").expect("create store");
        let s = Self::open(path, host.into()).expect("open").expect("store");
        for kind in ["task", "schedule"] {
            s.put_row(&tests::switch_row(kind, host, mode));
        }
        Arc::new(s)
    }

    /// Runs `f` in one `BEGIN IMMEDIATE` transaction. Callers check the mode.
    fn write<T>(
        &self,
        f: impl FnOnce(&Connection, &str, i64) -> rusqlite::Result<T>,
    ) -> Result<T, String> {
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| e.to_string())?;
        let out = f(&tx, &self.host, now_ms()).map_err(|e| match e {
            rusqlite::Error::InvalidParameterName(why) => why,
            e => e.to_string(),
        })?;
        tx.commit().map_err(|e| e.to_string())?;
        Ok(out)
    }
}

fn rejected(why: String) -> rusqlite::Error {
    rusqlite::Error::InvalidParameterName(why)
}

fn session_writer(session: &str) -> String {
    format!("jcode:{session}")
}

/// A `jcode:<session>` writer (not the supervisor).
fn is_session_writer(writer: &str) -> bool {
    writer.starts_with("jcode:") && writer != SUPERVISOR
}

struct Request<'a> {
    kind: &'a str,
    id: &'a str,
    topic: &'a str,
    owner: &'a str,
    parent: &'a str,
    data: Value,
    reason: &'a str,
}

/// A new request (`new`, or `cancelled` when its parent wanted is ending).
/// The same writer again is a no-op, another writer is refused.
fn request(conn: &Connection, now: i64, writer: &str, r: Request<'_>) -> rusqlite::Result<Wrote> {
    if let Some(cur) = get(conn, r.kind, r.id, "request")? {
        if cur.writer.as_deref() == Some(writer) {
            return Ok(Wrote::Unchanged);
        }
        return Err(rejected(format!(
            "id_taken: {}:{} by {:?}",
            r.kind, r.id, cur.writer
        )));
    }
    let parent_ending = match r.parent.split_once(':') {
        Some((k, id)) => {
            get(conn, k, id, "wanted")?.is_some_and(|w| w.state.as_deref() == Some("ending"))
        }
        None => false,
    };
    let row = Row {
        kind: r.kind.into(),
        id: r.id.into(),
        half: "request".into(),
        topic: Some(r.topic.into()),
        owner: Some(r.owner.into()),
        writer: Some(writer.into()),
        version: 1,
        seen_version: None,
        state: Some(if parent_ending { "cancelled" } else { "new" }.into()),
        parent: Some(r.parent.into()),
        data: r.data,
        reason: Some(if parent_ending {
            format!("cancelled: {} ending", r.parent)
        } else {
            r.reason.into()
        }),
        deadline_ms: None,
        seq: 0,
    };
    put(conn, now, &row)?;
    Ok(Wrote::Written)
}

/// The sender's only advance: `cancelled`, from any non-final state.
fn cancel_request(
    conn: &Connection,
    now: i64,
    writer: &str,
    r: &Row,
    reason: &str,
) -> rusqlite::Result<Wrote> {
    if r.writer.as_deref() != Some(writer) {
        return Err(rejected(format!("not_sender: {}:{}", r.kind, r.id)));
    }
    if r.state.as_deref().is_some_and(|s| FINAL.contains(&s)) {
        return Ok(Wrote::Unchanged);
    }
    let mut c = r.clone();
    c.version += 1;
    c.state = Some("cancelled".into());
    c.reason = Some(reason.into());
    put(conn, now, &c)?;
    Ok(Wrote::Written)
}

fn mode_in(conn: &Connection, kind: &str, host: &str) -> Mode {
    if rollback() {
        return Mode::Old;
    }
    if let Ok(Some(w)) = get(conn, "switch", &format!("{kind}:{host}"), "wanted")
        && w.state.as_deref() == Some("active")
        && let Some(m) = w
            .data
            .get("mode")
            .and_then(Value::as_str)
            .and_then(Mode::parse)
    {
        return m;
    }
    env_mode()
}

fn rollback() -> bool {
    std::env::var("JCODE_RECORDS_ROLLBACK").as_deref() == Ok("1")
}

fn env_mode() -> Mode {
    if rollback() {
        return Mode::Old;
    }
    std::env::var("JCODE_RECORDS_MODE")
        .ok()
        .and_then(|m| Mode::parse(&m))
        .unwrap_or_default()
}

const COLS: &str = "kind, id, half, topic, owner, writer, version, seen_version, state, parent, data, reason, deadline_ms, seq";

fn from_sql(r: &rusqlite::Row<'_>) -> rusqlite::Result<Row> {
    let data: String = r.get(10)?;
    Ok(Row {
        kind: r.get(0)?,
        id: r.get(1)?,
        half: r.get(2)?,
        topic: r.get(3)?,
        owner: r.get(4)?,
        writer: r.get(5)?,
        version: r.get(6)?,
        seen_version: r.get(7)?,
        state: r.get(8)?,
        parent: r.get(9)?,
        data: serde_json::from_str(&data).unwrap_or(Value::Null),
        reason: r.get(11)?,
        deadline_ms: r.get(12)?,
        seq: r.get(13)?,
    })
}

fn get(conn: &Connection, kind: &str, id: &str, half: &str) -> rusqlite::Result<Option<Row>> {
    conn.query_row(
        &format!("SELECT {COLS} FROM records WHERE kind = ?1 AND id = ?2 AND half = ?3"),
        params![kind, id, half],
        from_sql,
    )
    .optional()
}

fn open_children(conn: &Connection, parent: &str) -> rusqlite::Result<Vec<Row>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT {COLS} FROM records WHERE parent = ?1 AND half = 'request' \
         AND state NOT IN ('done', 'failed', 'cancelled') ORDER BY seq"
    ))?;
    stmt.query_map(params![parent], from_sql)?.collect()
}

/// Writes `row` with the next seq (callers hold the transaction).
fn put(conn: &Connection, now: i64, row: &Row) -> rusqlite::Result<()> {
    let last: i64 = conn
        .query_row("SELECT seq FROM records_seq WHERE one = 1", [], |r| {
            r.get(0)
        })
        .optional()?
        .unwrap_or(0);
    let seq = last + 1;
    conn.execute(
        "INSERT OR REPLACE INTO records (seq, kind, id, half, topic, owner, writer, version, \
         seen_version, state, parent, data, reason, deadline_ms, schema_v, updated_ms) \
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, 1, ?15)",
        params![
            seq,
            row.kind,
            row.id,
            row.half,
            row.topic,
            row.owner,
            row.writer,
            row.version,
            row.seen_version,
            row.state,
            row.parent,
            row.data.to_string(),
            row.reason,
            row.deadline_ms,
            now
        ],
    )?;
    conn.execute(
        "INSERT INTO records_seq (one, seq) VALUES (1, ?1) \
         ON CONFLICT(one) DO UPDATE SET seq = excluded.seq",
        params![seq],
    )?;
    Ok(())
}

fn take(body: &Value, keys: &[&str]) -> Map<String, Value> {
    let mut out = Map::new();
    if let Value::Object(map) = body {
        for key in keys {
            if let Some(v) = map.get(*key) {
                out.insert((*key).to_string(), v.clone());
            }
        }
    }
    out
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// The host name, as Erlang's `:inet.gethostname/0` gives it.
pub fn hostname() -> String {
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        // SAFETY: the buffer is valid for its length; gethostname NUL-terminates
        // on success (we also stop at the buffer end).
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
        if rc == 0 {
            let end = buf.iter().position(|b| *b == 0).unwrap_or(buf.len());
            return String::from_utf8_lossy(&buf[..end]).into_owned();
        }
    }
    std::env::var("HOSTNAME").unwrap_or_else(|_| "localhost".into())
}

/// `$JCODE_HOME/supervisor/records.db`.
pub fn default_path() -> Option<PathBuf> {
    Some(
        crate::storage::jcode_dir()
            .ok()?
            .join("supervisor")
            .join("records.db"),
    )
}

static SHARED: Mutex<Option<Arc<Store>>> = Mutex::new(None);

/// The process's store, opened on first use and kept. A store that is
/// missing (and not wanted by the environment) or fails to open is tried
/// again at the next call (the next link), so a later flip is picked up.
/// Blocking: call from `spawn_blocking`.
pub fn shared() -> Option<Arc<Store>> {
    let mut slot = SHARED.lock().unwrap_or_else(|e| e.into_inner());
    if slot.is_none() {
        let path = default_path()?;
        match Store::open(&path, hostname()) {
            Ok(store) => *slot = store.map(Arc::new),
            Err(e) => crate::logging::warn(&format!(
                "records: {} does not open, running old: {e}",
                path.display()
            )),
        }
    }
    slot.clone()
}

/// Runs `f` on `store` off the async runtime. `None` when the blocking task
/// failed (logged).
pub async fn blocking<T: Send + 'static>(
    store: &Arc<Store>,
    what: &'static str,
    f: impl FnOnce(&Store) -> T + Send + 'static,
) -> Option<T> {
    let store = Arc::clone(store);
    match tokio::task::spawn_blocking(move || f(&store)).await {
        Ok(out) => Some(out),
        Err(e) => {
            crate::logging::warn(&format!("records: {what} task failed: {e}"));
            None
        }
    }
}

/// [`blocking`] for a shadow write: a failure is logged, never returned
/// (the socket message is the source of truth in `shadow`).
pub async fn shadow(
    store: &Arc<Store>,
    what: &'static str,
    f: impl FnOnce(&Store) -> Result<Wrote, String> + Send + 'static,
) {
    if let Some(Err(e)) = blocking(store, what, f).await {
        crate::logging::warn(&format!("records: {what} not written: {e}"));
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use jcode_supervisor_protocol::{Priority, ScheduleTarget, TaskCommand};

    fn store(dir: &tempfile::TempDir) -> Store {
        let path = dir.path().join("records.db");
        // the supervisor creates the store; old mode never does
        std::fs::write(&path, b"").unwrap();
        Store::open(&path, "h1".into()).unwrap().unwrap()
    }

    pub(crate) fn switch_row(kind: &str, host: &str, mode: &str) -> Row {
        Row {
            kind: "switch".into(),
            id: format!("{kind}:{host}"),
            half: "wanted".into(),
            topic: Some(host.into()),
            owner: Some(format!("node:{host}")),
            writer: Some("hub".into()),
            version: 1,
            seen_version: None,
            state: Some("active".into()),
            parent: None,
            data: serde_json::json!({"mode": mode}),
            reason: None,
            deadline_ms: None,
            seq: 0,
        }
    }

    fn set_mode(s: &Store, kind: &str, mode: &str) {
        put(&s.conn(), 1, &switch_row(kind, "h1", mode)).unwrap();
    }

    fn task_req(id: &str) -> super::super::TaskStartReq {
        super::super::TaskStartReq {
            session_id: "s1".into(),
            task_id: id.into(),
            command: TaskCommand {
                shell: "sleep 1".into(),
                cwd: "/tmp".into(),
                env: None,
            },
            timeout_ms: None,
            notify: true,
            wake: false,
            progress: None,
            files: super::super::TaskFiles {
                status: "/tmp/s".into(),
                output: "/tmp/o".into(),
            },
        }
    }

    fn sched_req(id: &str) -> super::super::ScheduleCreateReq {
        super::super::ScheduleCreateReq {
            session_id: "s1".into(),
            schedule_id: id.into(),
            at: Some("2030-01-01T00:00:00Z".into()),
            every: None,
            task: "check".into(),
            target: ScheduleTarget::Resume,
            priority: Priority::Normal,
        }
    }

    #[test]
    fn missing_store_in_old_mode_is_not_created() {
        if env_mode() != Mode::Old {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("none").join("records.db");
        assert!(Store::open(&path, "h1".into()).unwrap().is_none());
        assert!(!dir.path().join("none").exists());
    }

    #[test]
    fn modes_are_per_kind_and_new_needs_the_cap() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        let caps = |ks: &[&str]| -> Vec<String> {
            ks.iter()
                .map(|k| jcode_supervisor_protocol::records_cap(k))
                .collect()
        };
        if env_mode() == Mode::Old {
            assert_eq!(s.modes(&[]), Modes::default());
            assert!(!s.modes(&[]).any_writes());
        }
        set_mode(&s, "task", "new");
        set_mode(&s, "schedule", "shadow");
        let both = s.modes(&caps(&["task", "schedule"]));
        // granted means the supervisor runs the kind new: Rust follows it
        assert_eq!((both.task, both.schedule), (Mode::New, Mode::New));
        let task_only = s.modes(&caps(&["task"]));
        assert_eq!(
            (task_only.task, task_only.schedule),
            (Mode::New, Mode::Shadow)
        );
        // without its cap, a kind's new runs as shadow
        let schedule_only = s.modes(&caps(&["schedule"]));
        assert_eq!(
            (schedule_only.task, schedule_only.schedule),
            (Mode::Shadow, Mode::New)
        );
        assert_eq!(s.modes(&[]).task, Mode::Shadow);
    }

    #[test]
    fn task_request_then_sender_cancel() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        assert_eq!(s.task_requested(&task_req("t1")).unwrap(), Wrote::Written);
        assert_eq!(s.task_requested(&task_req("t1")).unwrap(), Wrote::Unchanged);
        let r = s.get("task", "t1", "request").unwrap();
        assert_eq!(r.state.as_deref(), Some("new"));
        assert_eq!(r.writer.as_deref(), Some("jcode:s1"));
        assert_eq!(r.owner.as_deref(), Some(SUPERVISOR));
        assert_eq!(r.parent.as_deref(), Some("session_run:s1"));
        assert_eq!(r.data["effect_key"], "task:t1");
        assert_eq!(r.data["command"]["shell"], "sleep 1");
        assert_eq!(r.topic.as_deref(), Some("h1"));

        assert_eq!(
            s.task_cancelled("t1", None, "task.cancel").unwrap(),
            Wrote::Written
        );
        let c = s.get("task", "t1", "request").unwrap();
        assert_eq!((c.state.as_deref(), c.version), (Some("cancelled"), 2));
        assert_eq!(c.writer.as_deref(), Some("jcode:s1"));
        assert!(c.seq > r.seq);
        assert_eq!(
            s.task_cancelled("t1", Some("s1"), "again").unwrap(),
            Wrote::Unchanged
        );
    }

    #[test]
    fn sender_cancels_from_any_non_final_state() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        s.task_requested(&task_req("t1")).unwrap();
        // the supervisor accepted and started it
        let mut r = s.get("task", "t1", "request").unwrap();
        r.state = Some("running".into());
        r.version = 3;
        put(&s.conn(), 2, &r).unwrap();
        assert_eq!(
            s.task_cancelled("t1", Some("s1"), "task.cancel").unwrap(),
            Wrote::Written
        );
        let c = s.get("task", "t1", "request").unwrap();
        assert_eq!((c.state.as_deref(), c.version), (Some("cancelled"), 4));
    }

    #[test]
    fn cancel_by_someone_else_is_not_sender() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        s.task_requested(&task_req("t1")).unwrap();
        let err = s
            .task_cancelled("t1", Some("s2"), "task.cancel")
            .unwrap_err();
        assert!(err.contains("not_sender"), "{err}");
        assert_eq!(
            s.get("task", "t1", "request").unwrap().state.as_deref(),
            Some("new")
        );
        // a request the supervisor backfilled is not Rust's to cancel
        let mut r = s.get("task", "t1", "request").unwrap();
        r.writer = Some(SUPERVISOR.into());
        put(&s.conn(), 2, &r).unwrap();
        let err = s.task_cancelled("t1", None, "task.cancel").unwrap_err();
        assert!(err.contains("not_sender"), "{err}");
        let err = s.task_cancelled("nope", None, "task.cancel").unwrap_err();
        assert!(err.contains("not_found"), "{err}");
    }

    #[test]
    fn session_close_cancels_its_open_requests() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        s.task_requested(&task_req("t1")).unwrap();
        s.task_requested(&task_req("t2")).unwrap();
        s.task_cancelled("t2", None, "task.cancel").unwrap();
        let mut other = task_req("t3");
        other.session_id = "s2".into();
        s.task_requested(&other).unwrap();
        assert_eq!(s.session_closed("s1", "closed").unwrap(), vec!["t1"]);
        let st = |id| s.get("task", id, "request").unwrap().state.unwrap();
        assert_eq!(
            (st("t1"), st("t2"), st("t3")),
            ("cancelled".into(), "cancelled".into(), "new".into())
        );
    }

    #[test]
    fn schedule_want_idempotent_then_end_cancels_children_keeping_version() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        assert_eq!(s.schedule_wanted(&sched_req("c1")).unwrap(), Wrote::Written);
        assert_eq!(
            s.schedule_wanted(&sched_req("c1")).unwrap(),
            Wrote::Unchanged
        );
        let w = s.get("schedule", "c1", "wanted").unwrap();
        assert_eq!((w.version, w.state.as_deref()), (1, Some("active")));
        assert_eq!(w.deadline_ms, Some(1_893_456_000_000));
        assert_eq!(w.data["schedule_id"], "c1");
        assert_eq!(w.writer.as_deref(), Some("jcode:s1"));

        let mut later = sched_req("c1");
        later.task = "other".into();
        assert_eq!(s.schedule_wanted(&later).unwrap(), Wrote::Written);
        assert_eq!(s.get("schedule", "c1", "wanted").unwrap().version, 2);

        // an open wake under the schedule is cancelled with it
        request(
            &s.conn(),
            1,
            SUPERVISOR,
            Request {
                kind: "wake",
                id: "schedule_fired-c1",
                topic: "h1",
                owner: SUPERVISOR,
                parent: "schedule:c1",
                data: serde_json::json!({}),
                reason: "fired",
            },
        )
        .unwrap();
        assert_eq!(s.schedule_ended("c1").unwrap(), Wrote::Written);
        let e = s.get("schedule", "c1", "wanted").unwrap();
        assert_eq!((e.version, e.state.as_deref()), (3, Some("ending")));
        let wake = s.get("wake", "schedule_fired-c1", "request").unwrap();
        assert_eq!(
            (wake.state.as_deref(), wake.version),
            (Some("cancelled"), 1)
        );
        assert_eq!(s.schedule_ended("c1").unwrap(), Wrote::Unchanged);
        assert_eq!(
            s.schedule_wanted(&sched_req("c1")).unwrap(),
            Wrote::Unchanged
        );
    }

    #[test]
    fn schedule_of_another_decider_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        s.schedule_wanted(&sched_req("c1")).unwrap();
        let mut other = sched_req("c1");
        other.session_id = "s2".into();
        other.task = "x".into();
        assert!(
            s.schedule_wanted(&other)
                .unwrap_err()
                .contains("not_decider")
        );
        // nor may it be ended by a writer other than its decider
        let mut w = s.get("schedule", "c1", "wanted").unwrap();
        w.writer = Some(SUPERVISOR.into());
        s.put_row(&w);
        assert!(s.schedule_ended("c1").unwrap_err().contains("not_decider"));
        let w = s.get("schedule", "c1", "wanted").unwrap();
        assert_eq!(w.state.as_deref(), Some("active"), "left as it was");
    }

    #[test]
    fn request_by_other_writer_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        s.task_requested(&task_req("t1")).unwrap();
        let mut other = task_req("t1");
        other.session_id = "s2".into();
        assert!(s.task_requested(&other).unwrap_err().contains("id_taken"));
    }

    #[test]
    fn one_connection_serves_many_writes() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(&dir);
        for i in 0..200 {
            s.task_requested(&task_req(&format!("t{i}"))).unwrap();
        }
        let n: i64 = s
            .conn()
            .query_row(
                "SELECT count(*) FROM records WHERE kind = 'task'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 200);
    }

    /// Interop fixture for the supervisor's `records_test.exs` interop test:
    /// writes, at `JCODE_RECORDS_INTEROP_DB`, a task request, a cancelled task
    /// and a wanted+ended schedule. Run on purpose (`--ignored`); it fails
    /// without the variable. Its dump is committed as the supervisor's
    /// `test/fixtures/rust_interop.sql`: regenerate that after a change here.
    #[test]
    #[ignore = "writes the interop fixture: JCODE_RECORDS_INTEROP_DB=<path>"]
    fn interop_fixture() {
        let path = PathBuf::from(
            std::env::var("JCODE_RECORDS_INTEROP_DB")
                .expect("JCODE_RECORDS_INTEROP_DB must name the fixture path"),
        );
        let _ = std::fs::remove_file(&path);
        std::fs::write(&path, b"").unwrap();
        let s = Store::open(&path, "box".into()).unwrap().unwrap();
        for kind in ["task", "schedule"] {
            put(&s.conn(), 1, &switch_row(kind, "box", "new")).unwrap();
        }
        s.task_requested(&task_req("t1")).unwrap();
        s.task_requested(&task_req("t2")).unwrap();
        s.task_cancelled("t2", None, "task.cancel").unwrap();
        s.schedule_wanted(&sched_req("c1")).unwrap();
        s.schedule_wanted(&sched_req("c2")).unwrap();
        s.schedule_ended("c2").unwrap();
    }
}
