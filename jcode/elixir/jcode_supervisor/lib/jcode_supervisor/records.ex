defmodule JcodeSupervisor.Records do
  @moduledoc """
  The local records store of one jcode home (`$JCODE_HOME/supervisor/records.db`, lane F): `task` requests,
  `schedule` wanted/seen pairs and the `wake` requests they cause, in the shared records schema
  (`Polianka.Records.Sql`, compiled from polianka's source).

  One writer per half. jcode Rust writes the sender/decider halves straight into the db (rusqlite, WAL):
  `task` requests (`writer jcode:<session>`, state `new`, or `cancelled` by the sender) and `schedule` wanted rows.
  The supervisor (`jcode:supervisor`, the parent process holds the handle) writes only the owner halves: a task's
  `running -> done | failed | cancelled`, a schedule's seen (`armed`, `fired`, `gone`, `error`) and the `wake`
  requests it sends itself. Rows jcode Rust wrote are checked against the contract rules when they are pulled
  (`check_row/2`): an invalid request is failed and an invalid wanted row is seen `error`, both with the reason.
  The only rows the supervisor writes for the other side are the backfill of live old-path state at the flip to
  `new` (`backfill/3`): task requests as `jcode:supervisor` (role `jcode`), schedule wanted rows as their
  session (`jcode:<session_id>`, the schedule's decider). Final rows older than 30 days are pruned (`prune/3`).

  Modes per kind (`old | shadow | new`, switch record `switch` id `task:<host>` / `schedule:<host>`, data `mode`;
  `JCODE_RECORDS_MODE` when no switch record): read when the store opens and again on each jcode Rust `hello` (a
  reload), never per write. `old` writes nothing and never creates the db. `shadow` keeps the socket path and
  writes the owner halves next to it, logging differences (`shadow_diff/3`) and monitor violations (`monitor/2`).
  `new` runs the work from the records (`JcodeSupervisor.Records.TaskReconciler`,
  `JcodeSupervisor.Records.ScheduleReconciler`, pulled on a `records.hint` frame and every 5 s). Rollback
  (`:records_rollback` app env or `JCODE_RECORDS_ROLLBACK=1`) forces `old`; recovery still rebuilds the old path's
  live state from open records (`recover/1`), so a rollback loses nothing. A store that cannot be opened or read
  degrades to `old`; no store error reaches the caller.
  """

  require Logger

  alias Exqlite.Sqlite3
  alias Polianka.Records.{Kinds, Record, Rules, Sql}

  @me "jcode:supervisor"
  @modes ~w(old shadow new)
  @kinds ~w(task schedule)
  @open_req ~w(new accepted running)

  defstruct [:db, :path, :host, :fixed, modes: %{}]

  @type t :: %__MODULE__{
          db: reference() | nil,
          path: Path.t() | nil,
          host: String.t(),
          fixed: String.t() | nil,
          modes: %{String.t() => String.t()}
        }

  @doc "The supervisor's writer id."
  def me, do: @me

  @doc "`records.db` next to the outbox queue (`$JCODE_HOME/supervisor/records.db` by default)."
  def default_path(outbox_path \\ JcodeSupervisor.Outbox.default_path()),
    do: Path.join(Path.dirname(outbox_path), "records.db")

  @doc """
  Opens the store and reads the modes. Options: `:path`, `:host` (switch topic, default the hostname), `:mode`
  (fixed mode for every kind, tests). The db file is created only when a non-`old` mode is asked for (option or
  env); an existing file is always opened (its open rows are recovered even in `old`). A store that cannot open
  leaves `db: nil`: every kind is `old`.
  """
  def open(opts \\ []) do
    path = Keyword.get_lazy(opts, :path, &default_path/0)
    host = Keyword.get_lazy(opts, :host, fn -> :inet.gethostname() |> elem(1) |> to_string() end)
    rec = %__MODULE__{path: path, host: host, fixed: opts[:mode]}
    rec = if File.exists?(path) or wants_store?(rec), do: connect(rec), else: rec
    reload(rec)
  end

  defp wants_store?(rec),
    do: not rollback?() and (rec.fixed in ~w(shadow new) or env_mode() in ~w(shadow new))

  defp connect(rec) do
    with :ok <- File.mkdir_p(Path.dirname(rec.path)),
         {:ok, db} <- Sqlite3.open(rec.path) do
      init_db(rec, db)
    else
      e -> unavailable(rec, e)
    end
  end

  defp init_db(rec, db) do
    :ok = Sqlite3.execute(db, "PRAGMA journal_mode = WAL")
    # Every call runs inside the Parent: a lock jcode Rust holds may stall it for at most this long, then the
    # call fails like any store error (logged, the caller degrades as documented).
    :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = 250")
    Sql.create!(db)
    %{rec | db: db}
  rescue
    e ->
      Sqlite3.close(db)
      unavailable(rec, e)
  end

  defp unavailable(rec, e) do
    Logger.warning("jcode-supervisor: records store #{rec.path} unavailable (#{inspect(e)}), using old paths")
    rec
  end

  def close(%__MODULE__{db: nil}), do: :ok
  def close(%__MODULE__{db: db}), do: Sqlite3.close(db)

  @doc "Whether a store is open."
  def store?(%__MODULE__{db: db}), do: db != nil
  def store?(_), do: false

  ## Modes

  @doc """
  Reads the modes again (at open and on each jcode Rust `hello`, with the `caps` it sent). `new` needs jcode Rust
  to write the records of that kind, so a `new` kind whose `records:<kind>` cap is missing runs `shadow`.
  """
  def reload(%__MODULE__{} = rec, caps \\ caps()) do
    modes =
      Map.new(@kinds, fn k ->
        m = read_mode(rec, k)
        {k, if(m == "new" and cap(k) not in caps, do: "shadow", else: m)}
      end)

    %{rec | modes: modes}
  end

  @doc "The hello cap of `kind`: jcode Rust sends it for every kind it can write records of."
  def cap(kind), do: "records:" <> kind

  @doc "Every records cap."
  def caps, do: Enum.map(@kinds, &cap/1)

  @doc """
  The caps granted in the hello reply: exactly the kinds this supervisor runs `new` (call after `reload/2` with
  the hello's caps). jcode Rust runs a kind `new` iff its cap is granted, so both sides agree per kind.
  """
  def granted(rec), do: for(k <- @kinds, new?(rec, k), do: cap(k))

  defp read_mode(%__MODULE__{db: nil}, _kind), do: "old"

  defp read_mode(rec, kind) do
    cond do
      rollback?() -> "old"
      rec.fixed in @modes -> rec.fixed
      m = switch_mode(rec, kind) -> m
      (m = env_mode()) in @modes -> m
      true -> "old"
    end
  end

  @doc ~s(`"old"`, `"shadow"` or `"new"` for `kind` (`"task"` or `"schedule"`\), as last read.)
  def mode(%__MODULE__{db: db, modes: modes}, kind) when db != nil, do: Map.get(modes, kind, "old")
  def mode(_rec, _kind), do: "old"

  def writes?(rec, kind), do: mode(rec, kind) != "old"
  def new?(rec, kind), do: mode(rec, kind) == "new"
  def any_new?(rec), do: Enum.any?(@kinds, &new?(rec, &1))
  def any_writes?(rec), do: Enum.any?(@kinds, &writes?(rec, &1))

  @doc "Sets the switch record of `kind` on this machine (writer `hub`, the local stand-in for the hub decider)."
  def set_mode(%__MODULE__{db: db} = rec, kind, mode) when mode in @modes and db != nil do
    write(rec, "hub", [
      {:want, "switch", "#{kind}:#{rec.host}", %{topic: rec.host, owner: "node:#{rec.host}", merge: %{"mode" => mode}}}
    ])
  end

  defp switch_mode(rec, kind) do
    case get(rec, "switch", "#{kind}:#{rec.host}", "wanted") do
      %Record{state: "active", data: %{"mode" => m}} when m in @modes -> m
      _ -> nil
    end
  end

  defp env_mode, do: System.get_env("JCODE_RECORDS_MODE")

  defp rollback? do
    Application.get_env(:jcode_supervisor, :records_rollback, false) == true or
      System.get_env("JCODE_RECORDS_ROLLBACK") == "1"
  end

  ## Store access (never raises)

  @doc "Applies `ops` as `writer` in one transaction: `{:ok, records}` or `{:error, why}` (logged, never raises)."
  def write(%__MODULE__{db: nil}, _writer, _ops), do: {:error, :no_store}

  def write(%__MODULE__{db: db}, writer, ops) do
    now = System.system_time(:millisecond)

    case Sql.transact(db, fn -> Sql.apply_ops(db, writer, ops, now) end) do
      {:ok, _} = ok ->
        ok

      {:error, why} = e ->
        Logger.warning("jcode-supervisor: records write by #{writer} rejected: #{inspect(why)} (#{inspect(ops)})")
        e
    end
  rescue
    e ->
      Logger.warning("jcode-supervisor: records write failed: #{Exception.message(e)}")
      {:error, :store_failed}
  end

  def get(%__MODULE__{db: nil}, _k, _id, _h), do: nil

  def get(%__MODULE__{db: db}, kind, id, half) do
    Sql.get(db, kind, id, half)
  rescue
    e -> read_failed(e, nil)
  end

  def list(%__MODULE__{db: nil}, _filters), do: []

  def list(%__MODULE__{db: db}, filters) do
    Sql.list(db, filters)
  rescue
    e -> read_failed(e, [])
  end

  @doc "Rows after `cursor` (oldest first): `{rows, next_cursor}`; `{[], cursor}` on any store error."
  def since(%__MODULE__{db: nil}, cursor, _filters, _limit), do: {[], cursor}

  def since(%__MODULE__{db: db}, cursor, filters, limit) do
    Sql.since(db, cursor, filters, limit)
  rescue
    e -> read_failed(e, {[], cursor})
  end

  @doc "The store's last sequence number (0 without a store)."
  def last_seq(%__MODULE__{db: nil}), do: 0

  def last_seq(%__MODULE__{db: db}) do
    Sql.last_seq(db)
  rescue
    e -> read_failed(e, 0)
  end

  defp read_failed(e, default) do
    Logger.warning("jcode-supervisor: records read failed: #{Exception.message(e)}")
    default
  end

  ## Checking rows jcode Rust wrote

  @doc """
  Replays the creation of a row written by another writer through `Polianka.Records.Rules`: `:ok`,
  `{:cancelled, reason}` (a request whose parent was ending) or `{:error, why}`. Kind checks on top: the owner is
  the supervisor, a session writer names its own session, a task request carries a command.
  """
  def check_row(rec, %Record{half: "request"} = r) do
    f = %{topic: r.topic, owner: r.owner, parent: r.parent, data: r.data, deadline_ms: r.deadline_ms, reason: r.reason}

    with :ok <- kind_check(r),
         {:ok, [made]} <- Rules.check({:request, r.kind, r.id, f}, r.writer, r.updated_ms, lookup_but(rec, r)) do
      if made.state == "cancelled" and r.state == "new", do: {:cancelled, made.reason}, else: :ok
    end
  end

  def check_row(_rec, %Record{half: "wanted"} = w) do
    if Kinds.decider?(w.kind, w.writer || ""), do: kind_check(w), else: {:error, :not_decider}
  end

  defp kind_check(r) do
    sid = r.data["session_id"]

    cond do
      r.owner != @me -> {:error, :bad_owner}
      not is_binary(sid) -> {:error, :no_session}
      r.writer not in [@me, "jcode:#{sid}"] -> {:error, :wrong_session}
      r.kind == "task" and not is_map(r.data["command"]) -> {:error, :no_command}
      r.kind == "schedule" and r.data["schedule_id"] != r.id -> {:error, :wrong_id}
      true -> :ok
    end
  end

  defp lookup_but(rec, %Record{kind: k, id: id, half: h}) do
    fn
      ^k, ^id, ^h -> nil
      kind, i, half -> get(rec, kind, i, half)
    end
  end

  ## Tasks (owner half)

  @doc """
  Before an old-path `task.start` runs (shadow or new): `:ok`, or `{:error, :cancelled, message}` when jcode Rust
  cancelled the request (or it ended) before the supervisor accepted it.
  """
  def task_admit(rec, task_id) do
    case writes?(rec, "task") && get(rec, "task", task_id, "request") do
      %Record{state: s, reason: why} when s in ~w(cancelled failed done) ->
        {:error, :cancelled, "task #{task_id} is already #{s} (#{why})"}

      _ ->
        :ok
    end
  end

  @doc """
  A task accepted by `Tasks.start/2`: its request (written by jcode Rust) moves to `running`. Returns the write's
  result (`{:ok, []}` when there is nothing to move, `{:error, why}` when the write failed).
  """
  def task_started(rec, task_id, reply) do
    case writes?(rec, "task") && get(rec, "task", task_id, "request") do
      %Record{state: s} when s in ~w(new accepted) ->
        advance(rec, "task", task_id, "running", "started", Map.take(reply, ~w(os_pid started_at)))

      _ ->
        {:ok, []}
    end
  end

  @doc "A task request that could not start: `failed` with the reason."
  def task_failed(rec, task_id, reason), do: advance(rec, "task", task_id, "failed", reason, %{})

  @doc "A request the supervisor cancels (its parent closed, or its sender cancelled it in a parent ending)."
  def task_cancelled(rec, task_id, reason), do: advance(rec, "task", task_id, "cancelled", reason, %{})

  defp advance(rec, kind, id, state, reason, data),
    do: write(rec, @me, [{:advance, kind, id, state, %{reason: reason, data: data}}])

  @doc """
  A `task_done` event: the task's final state and its `wake` request in one transaction. `kill_all` events of a
  Rust that went away come here too.
  """
  def task_done(rec, %{"payload" => p} = event) do
    if store?(rec) do
      {state, reason} = final_state(p)
      data = Map.take(p, ~w(state exit_code duration_ms))

      # A request its sender cancelled already is final, and a task with no request (old Rust) has none to move:
      # only the wake is new. In `old` (a rollback) an open request is still closed, so a later restart does not
      # report it lost, but no wake row is written.
      advance =
        case get(rec, "task", p["task_id"], "request") do
          %Record{state: s} when s in @open_req ->
            [{:advance, "task", p["task_id"], state, %{reason: reason, data: data}}]

          _ ->
            []
        end

      wake = if writes?(rec, "task"), do: [wake_op(rec, event, "task:#{p["task_id"]}")], else: []
      if advance ++ wake != [], do: write(rec, @me, advance ++ wake)
    end

    rec
  end

  defp final_state(%{"state" => "completed"}), do: {"done", "exit 0"}
  defp final_state(%{"state" => "cancelled"}), do: {"cancelled", "cancelled"}
  defp final_state(%{"state" => "timed_out"}), do: {"failed", "timed_out"}
  defp final_state(%{"state" => "lost"}), do: {"failed", "lost"}
  defp final_state(p), do: {"failed", "exit #{p["exit_code"]}"}

  @doc """
  Sessions closed (`session.close`, with their descendants): their task requests not yet running are cancelled
  (the owner's move, ChildStopsFirst); running ones are killed by `Tasks.cancel_sessions/2` and end `cancelled`
  through `task_done/2`. Returns the ids cancelled here.
  """
  def sessions_closed(rec, session_ids) do
    if writes?(rec, "task") do
      for sid <- session_ids,
          r <- list(rec, kind: "task", half: "request", parent: "session_run:#{sid}", states: ~w(new accepted)),
          r.owner == @me,
          match?({:ok, _}, task_cancelled(rec, r.id, "session #{sid} closed")),
          do: r.id
    else
      []
    end
  end

  ## Schedules (owner half)

  @doc "A schedule armed by the old path (`schedule.create`): seen `armed` when jcode Rust wrote its wanted row."
  def schedule_created(rec, id) do
    case writes?(rec, "schedule") && get(rec, "schedule", id, "wanted") do
      %Record{state: "active"} = w -> see_once(rec, w, "armed", "timer armed")
      _ -> :ok
    end

    rec
  end

  @doc "A schedule cancelled by the old path (`schedule.cancel`): seen `gone` once jcode Rust ended its wanted row."
  def schedule_cancelled(rec, id) do
    case writes?(rec, "schedule") && get(rec, "schedule", id, "wanted") do
      %Record{state: "ending"} = w -> see_once(rec, w, "gone", "schedule.cancel")
      _ -> :ok
    end

    rec
  end

  @doc "Seen `state` at the wanted row's version, unless already seen there."
  def see_once(rec, %Record{} = w, state, reason) do
    case get(rec, w.kind, w.id, "seen") do
      %Record{seen_version: v} when v >= w.version -> :ok
      _ -> see(rec, w, state, reason)
    end
  end

  def see(rec, %Record{} = w, state, reason, data \\ %{}),
    do: write(rec, @me, [{:see, w.kind, w.id, %{seen_version: w.version, state: state, reason: reason, data: data}}])

  @doc """
  Whether a fire may be delivered: not when its schedule's wanted row (if any) is no longer `active`, as when
  it is `ending` (cancelled while the timer was already firing). Only in `new`: in `shadow`/`old` the old path
  decides. A schedule with no record fires.
  """
  def fire_wanted?(rec, %{"payload" => %{"schedule_id" => id}}) do
    case new?(rec, "schedule") && get(rec, "schedule", id, "wanted") do
      %Record{state: state} when state != "active" -> false
      _ -> true
    end
  end

  def fire_wanted?(_rec, _event), do: true

  @doc "A schedule fired: seen `fired` and the `wake` request, one transaction (REQ_FIRST). Dropped if not wanted."
  def schedule_fired(rec, %{"payload" => %{"schedule_id" => id}} = event) do
    if store?(rec) and fire_wanted?(rec, event) do
      # In `old` (a rollback) the fire is still seen, so a restart does not arm it again, but no wake row is written.
      wake = if writes?(rec, "schedule"), do: [wake_op(rec, event, "schedule:#{id}")], else: []

      seen =
        case get(rec, "schedule", id, "wanted") do
          %Record{owner: @me} = w ->
            [{:see, "schedule", id, %{seen_version: w.version, state: "fired", reason: "timer fired"}}]

          _ ->
            []
        end

      wake = if seen == [], do: Enum.map(wake, &put_elem(&1, 3, %{elem(&1, 3) | parent: nil})), else: wake
      if seen ++ wake != [], do: write(rec, @me, seen ++ wake)
    end

    rec
  end

  ## Wakes

  defp wake_op(rec, event, parent) do
    {:request, "wake", event["event_id"],
     %{
       topic: rec.host,
       owner: @me,
       parent: parent,
       data: Map.put(event, "effect_key", event["event_id"]),
       reason: event["kind"]
     }}
  end

  @doc "jcode Rust answered a deliver (`accepted | duplicate | session_gone`) or it was dropped: the wake is done."
  def wake_settled(rec, event_id, result) do
    # Also in `old` with a store: a wake written before a rollback is closed when it is delivered.
    case store?(rec) && get(rec, "wake", event_id, "request") do
      %Record{state: s} when s in @open_req ->
        state = if result in ~w(accepted duplicate), do: "done", else: "failed"
        advance(rec, "wake", event_id, state, to_string(result), %{})

      _ ->
        :ok
    end

    rec
  end

  ## Backfill (flip to new)

  @doc """
  At the flip to `new`: live old-path state with no record gets one, so the reconcilers own it from here.
  `tasks` are `Tasks.list/2` statuses, `schedules` `Schedules.list/2` specs. Task requests are written as
  `jcode:supervisor`, schedule wanted rows as their session (`jcode:<session_id>`), the decider.
  """
  def backfill(rec, tasks, schedules) do
    t = if new?(rec, "task"), do: Enum.count(tasks, &backfill_task(rec, &1)), else: 0
    s = if new?(rec, "schedule"), do: Enum.count(schedules, &backfill_schedule(rec, &1)), else: 0
    if t + s > 0, do: Logger.info("jcode-supervisor: records backfill: #{t} task(s), #{s} schedule(s)")
    {t, s}
  end

  defp backfill_task(rec, %{"state" => "running", "task_id" => id} = status) do
    get(rec, "task", id, "request") == nil and
      match?(
        {:ok, _},
        write(rec, @me, [
          {:request, "task", id,
           %{
             topic: rec.host,
             owner: @me,
             parent: status["session_id"] && "session_run:#{status["session_id"]}",
             data: %{"session_id" => status["session_id"], "effect_key" => "task:#{id}", "backfill" => true},
             reason: "backfill"
           }},
          {:advance, "task", id, "running", %{reason: "backfill", data: Map.take(status, ~w(os_pid started_at))}}
        ])
      )
  end

  defp backfill_task(_rec, _status), do: false

  defp backfill_schedule(rec, %{"schedule_id" => id} = spec) do
    data = Map.take(spec, ~w(session_id schedule_id at every task target priority))

    # The wanted half is the session's decision (its decider is `jcode:<session>`), as if Rust had written it.
    writer = "jcode:#{spec["session_id"]}"

    get(rec, "schedule", id, "wanted") == nil and is_binary(spec["session_id"]) and
      case write(rec, writer, [{:want, "schedule", id, %{topic: rec.host, owner: @me, data: data, reason: "backfill"}}]) do
        {:ok, [w | _]} -> match?({:ok, _}, see(rec, w, "armed", "backfill"))
        _ -> false
      end
  end

  ## Recovery (a fresh supervisor VM)

  @doc """
  What a fresh supervisor must redo from records: `%{lost: events, schedules: bodies, wakes: events}`. Runs in
  every mode with a store (after a rollback the old path rebuilds its live state from here): tasks that were
  `running` have no port in a fresh VM and become `failed` (`lost`) with their wake; schedules wanted and not
  fired are re-armed; wakes not acked are queued again. Requests still `new` are left to the task reconciler.

  A lost task is never re-run under its id, by design (review F.r2 "a task is lost on supervisor restart"): the
  wrapper's process group died with the port, its side effects may have half-happened, and a final row is
  idempotent. The session gets the `lost` wake and decides; a retry is a new request with a new id.
  """
  def recover(rec) do
    # Open wakes first: the ones written for lost tasks below are already in `lost`.
    wakes = for w <- list(rec, kind: "wake", half: "request", states: @open_req), do: Map.delete(w.data, "effect_key")
    %{lost: lose_running_tasks(rec), schedules: unfired_schedules(rec), wakes: wakes}
  end

  defp lose_running_tasks(rec) do
    for t <- list(rec, kind: "task", half: "request", states: ~w(accepted running)), t.owner == @me do
      d = t.data
      sid = d["session_id"]

      event = %{
        "event_id" => "task_done-#{t.id}",
        "session_id" => sid,
        "kind" => "task_done",
        "wake" => d["wake"] == true,
        "payload" => %{
          "task_id" => t.id,
          "state" => "failed",
          "exit_code" => -1,
          "duration_ms" => 0,
          "notify" => d["notify"] == true,
          "tail" => "task lost: the jcode supervisor restarted while it ran"
        }
      }

      Logger.warning("jcode-supervisor: task #{t.id} (session #{sid}) lost in a restart, marking it failed")
      write(rec, @me, [{:advance, "task", t.id, "failed", %{reason: "lost"}}, wake_op(rec, event, "task:#{t.id}")])
      event
    end
  end

  @doc "Active schedule wanted rows whose timer should be armed (not fired, not seen `error`), as create bodies."
  def unfired_schedules(rec) do
    for w <- list(rec, kind: "schedule", half: "wanted", states: ["active"]),
        w.owner == @me,
        seen = get(rec, "schedule", w.id, "seen"),
        seen == nil or seen.seen_version < w.version or seen.state == "armed",
        do: w.data
  end

  ## Shadow

  @doc """
  Compares the old path's live view with the records (shadow mode): `tasks` (`Tasks.list/2`) against open task
  requests, `schedules` (`Schedules.list/2`) against armed schedules. Returns the differences; the caller logs
  those that persist across two checks (a fire or exit still in its mailbox shows up once).
  """
  def shadow_diff(rec, tasks, schedules), do: task_diffs(rec, tasks) ++ schedule_diffs(rec, schedules)

  defp task_diffs(rec, tasks) do
    if writes?(rec, "task") do
      live = for t <- tasks, t["state"] == "running", into: MapSet.new(), do: t["task_id"]

      recs =
        for r <- list(rec, kind: "task", half: "request", states: ~w(accepted running)), into: MapSet.new(), do: r.id

      for(id <- MapSet.difference(live, recs), do: {:task_without_record, id}) ++
        for id <- MapSet.difference(recs, live), do: {:record_without_task, id}
    else
      []
    end
  end

  defp schedule_diffs(rec, schedules) do
    if writes?(rec, "schedule") do
      live = MapSet.new(schedules, & &1["schedule_id"])
      recs = rec |> unfired_schedules() |> MapSet.new(& &1["schedule_id"])

      for(id <- MapSet.difference(live, recs), do: {:schedule_without_record, id}) ++
        for id <- MapSet.difference(recs, live), do: {:record_without_timer, id}
    else
      []
    end
  end

  ## Monitors (spec: must stay at zero)

  @monitor_batch 500

  @doc """
  The spec's monitors over this store: a seen version above its wanted version, a final request that changed, an
  open request past its deadline with no reason, an effect key used by two requests. Incremental: `monitor` is
  the previous call's state (`%{}` at first); only rows written since its cursor are read, at most
  #{@monitor_batch} per call (a backlog is caught up over the next calls), plus the open requests for deadlines.
  Returns `{violations, monitor}`; pass `monitor` to the next call. Rows must be written through a seq-bumping
  writer (both sides are): a change made without a new seq is not seen.
  """
  def monitor(rec, monitor \\ %{}) do
    if any_writes?(rec), do: monitor_rows(rec, monitor), else: {[], monitor}
  end

  defp monitor_rows(rec, m) do
    m = Map.merge(%{cursor: 0, finals: %{}, keys: %{}}, m)
    {rows, cursor} = since(rec, m.cursor, [kinds: @kinds ++ ["wake"]], @monitor_batch)
    requests = Enum.filter(rows, &(&1.half == "request"))
    {changed, finals} = final_changed(requests, m.finals)
    {twice, keys} = keys_twice(requests, m.keys)
    open = list(rec, half: "request", kinds: @kinds ++ ["wake"], states: @open_req)
    violations = seen_ahead(rec, rows) ++ changed ++ past_deadline(open) ++ twice
    {violations, %{m | cursor: cursor, finals: finals, keys: keys}}
  end

  defp seen_ahead(rec, rows) do
    for s <- rows,
        s.half == "seen",
        w = get(rec, s.kind, s.id, "wanted"),
        w != nil and s.seen_version > w.version,
        do: {:seen_ahead, s.kind, s.id}
  end

  # `finals` maps a final request to `{state, version, updated_ms}` (dropped again by `prune/3`).
  defp final_changed(requests, finals) do
    Enum.reduce(requests, {[], finals}, fn r, {v, finals} ->
      v =
        case finals[{r.kind, r.id}] do
          {state, version, _} when state != r.state or version != r.version -> [{:final_changed, r.kind, r.id} | v]
          _ -> v
        end

      finals =
        if Record.final?(r), do: Map.put(finals, {r.kind, r.id}, {r.state, r.version, r.updated_ms}), else: finals

      {v, finals}
    end)
  end

  defp past_deadline(open) do
    now = System.system_time(:millisecond)

    for r <- open,
        is_integer(r.deadline_ms) and r.deadline_ms < now and r.reason in [nil, ""],
        do: {:past_deadline, r.kind, r.id}
  end

  # `keys` maps an effect key to the request that first used it.
  defp keys_twice(requests, keys) do
    Enum.reduce(requests, {[], keys}, fn r, {v, keys} ->
      case r.data["effect_key"] do
        key when is_binary(key) ->
          case keys[key] do
            nil -> {v, Map.put(keys, key, {r.kind, r.id})}
            {k, id} when k == r.kind and id == r.id -> {v, keys}
            _ -> {[{:effect_key_twice, key} | v], keys}
          end

        _ ->
          {v, keys}
      end
    end)
  end

  ## Retention

  @retain_ms 30 * 24 * 3_600_000

  @doc """
  Retention (spec: finished requests older than 30 days are removed): deletes final `task`/`wake` requests and
  `ended` schedules (wanted and seen) last changed before `now - #{div(@retain_ms, 86_400_000)} days`, and forgets
  them in `monitor` (`monitor/2` state). Supervisor-owned kinds only; deletes do not move the seq. Returns
  `{deleted, monitor}`; nothing in `old` or on a store error.
  """
  def prune(rec, monitor \\ %{}, now \\ System.system_time(:millisecond))

  def prune(%__MODULE__{db: db} = rec, monitor, now) when db != nil and is_integer(now) do
    if any_writes?(rec), do: prune_rows(rec, monitor, now - @retain_ms), else: {0, monitor}
  end

  def prune(_rec, monitor, _now), do: {0, monitor}

  defp prune_rows(%{db: db}, monitor, cutoff) do
    final = Enum.map_join(Record.final_states(), ", ", &"'#{&1}'")

    {:ok, n} =
      Sql.transact(db, fn ->
        :ok =
          Sqlite3.execute(
            db,
            "DELETE FROM records WHERE half = 'request' AND kind IN ('task', 'wake') " <>
              "AND state IN (#{final}) AND updated_ms < #{cutoff}"
          )

        {:ok, a} = Sqlite3.changes(db)

        :ok =
          Sqlite3.execute(
            db,
            "DELETE FROM records WHERE kind = 'schedule' AND half IN ('wanted', 'seen') AND id IN " <>
              "(SELECT id FROM records WHERE kind = 'schedule' AND half = 'wanted' AND state = 'ended' " <>
              "AND updated_ms < #{cutoff})"
          )

        {:ok, b} = Sqlite3.changes(db)
        {:ok, a + b}
      end)

    if n > 0, do: Logger.info("jcode-supervisor: records retention removed #{n} row(s)")
    {n, forget(monitor, cutoff)}
  rescue
    e -> read_failed(e, {0, monitor})
  end

  defp forget(%{finals: finals, keys: keys} = m, cutoff) do
    {old, kept} = Enum.split_with(finals, fn {_, {_, _, upd}} -> upd < cutoff end)
    old = Map.new(old)
    keys = Map.reject(keys, fn {_, ki} -> Map.has_key?(old, ki) end)
    %{m | finals: Map.new(kept), keys: keys}
  end

  defp forget(m, _cutoff), do: m
end
