defmodule Polianka.Records.Monitors do
  @moduledoc """
  Live monitors (spec c14 "Live monitors", c15 s2.5): one monitor per safety property of `recs.qnt`, plus generic
  checks every record kind must pass, read over the real records stores, and one deadline monitor per liveness
  property (`source: :liveness`, see `@live`; shown, never blocking).

  A check is a map `%{prop, lane, source, kinds, doc}`:

    * `source: :records`: `check(prop, recs, ctx)` is a pure function over the records of one store (a list of
      `Polianka.Records.Record`) returning violations. Tests and the trace replay call them without processes.
    * `source: :breach`: a moment, not a state (a kill mid tool, a refused send). The owning lane calls
      `breach/3` where its code detects the bad thing; the count comes from `Monitors.Log`.
    * `source: :cards`: open cards (D2); `:no_data` until cards are records (answers I Q6), breaches still count.

  A violation is `%{prop, store, topic, kind, id, detail}`. Status per property: `:zero`, `:nonzero`,
  `:no_data` (no record of its kinds anywhere and no breach: a gap, never shown as zero) or `:unreadable`
  (every store failed to read).

  Data field names read here (build/answers.md G7 and the lane designs): `effect_key` on once-only requests;
  `copy_check` seen data `prefix` (false = copy not a prefix of home), `extra` (copy rows the home lacks), `dups`;
  `sandbox` seen `fail_starts`; `session_run` seen `daemons`; `release` seen `installs` (version => count);
  `message` data `model_got`; `land` data `repo`; `watch` seen data `typed`, `out`, `outputs` (NoFalseDone re-reads
  the last check); `monitor` seen data `counts`
  (machine monitors run in lane A's agent and report with `report/3`).
  """

  alias Polianka.Records.{Kinds, Monitors.Log, Record, Store}
  alias Polianka.Watches.Monitor, as: WatchMonitor

  @qmax 2
  @samples 5
  # a request may sit past its deadline this long before the runner sweep must have written its reason
  @grace_ms 120_000

  @type violation :: %{
          prop: String.t(),
          store: String.t() | nil,
          topic: String.t() | nil,
          kind: String.t() | nil,
          id: String.t() | nil,
          detail: String.t()
        }

  # {prop, lane, source, kinds, doc}
  @props [
    {"SeenNotAboveWanted", "0", :records, :all, "seen version above wanted, or seen without wanted (rule 2)"},
    {"FinalNeverChanges", "0", :records, :all, "a final request changed or became open again (rule 10)"},
    {"DeadlineHasReason", "0", :records, :all, "past its deadline (plus sweep grace) without a reason (rules 7, 9)"},
    {"EffectKeyOnce", "0", :records, :all, "two live requests of one kind with one effect_key (G7)"},
    {"ValidShape", "0", :records, :all, "record fails Record.validate/1 (schema drift)"},
    {"CopyFromHome", "G", :records, ~w(copy_check), "hub copy holds rows the home lacks"},
    {"CopyIsPrefix", "G", :records, ~w(copy_check), "hub copy is not a prefix of the home log"},
    {"NoDupRows", "G", :records, ~w(copy_check), "one message id twice in a log or copy"},
    {"AtMostOnceToModel", "D1", :records, ~w(message), "one message handed to the model twice"},
    {"NeverRefused", "D1", :breach, [], "a send answered refused (\"Not sent\")"},
    {"DraftOnlyOnAccept", "D1", :breach, [], "draft cleared without an accepted message"},
    {"StatusTruthful", "D1", :records, ~w(message), "message done while the model never got it"},
    {"NotSentMeansNotSent", "D1", :records, ~w(message), "message failed after the model got it"},
    {"DisplayNoHole", "L", :breach, [], "page shows more rows than its source"},
    {"TuiNoHole", "D2", :breach, [], "TUI shows more rows than the topic log"},
    {"SingleDaemon", "A", :records, ~w(session_run), "two daemons for one session"},
    {"NoKillMidTool", "A", :breach, [], "daemon killed while a tool call was open"},
    {"StartOnlyLeased", "A", :breach, [], "daemon started without the topic lease"},
    {"CrashLoopBounded", "A", :records, ~w(sandbox), "more failed starts than the quarantine bound"},
    {"OneInstallEach", "A", :records, ~w(release), "one release installed twice on a machine"},
    {"NoBootRefusal", "E", :records, ~w(reload land prune adhoc spawn handoff), "request refused: no route"},
    {"NoWrongModelTurn", "B", :breach, [], "turn ran with stale session settings"},
    {"NoUnauthorizedRun", "E", :records, :all, "request written by a role that is neither decider nor owner"},
    {"NoLiliForDeclared", "E", :cards, [], "open card for declared work (cards land with D2)"},
    {"OneMergeEach", "E", :records, ~w(land), "one land merged twice"},
    {"OneLive", "E", :records, ~w(land), "two lands running on one repo"},
    {"OneRunEach", "E", :records, ~w(prune), "one prune run twice"},
    {"NoSilentRun", "E", :records, ~w(action), "action running with no output past the silence limit and no reason"},
    {"GrantWithinWanted", "C", :records, ~w(grant), "grant applied beyond or unlike the wanted grant"},
    {"GrantNoLapse", "C", :breach, [], "call denied while its grant was active"},
    {"NoWriteOutsideGrant", "C", :breach, [], "write allowed after the grant was revoked"},
    {"GrantAppliedByNextCall", "C", :breach, [], "call decided by a grant older than the stored one"},
    {"ChildStopsFirst", "F", :breach, [], "parent stopped before its child"},
    {"StaleCardNeverBlocks", "D2", :cards, [], "open card for a resolved request (cards land with D2)"},
    {"OneHome", "H", :records, ~w(topic_home), "topic running on two machines"},
    {"NoFalseDone", "J", :records, ~w(watch), "watch said done for a job that did not end ok"},
    {"OnceEach", "D2", :records, ~w(ask_answer wake message), "one answer, wake or message delivered twice"}
  ]

  # Liveness (recs.qnt `eventually`): a deadline monitor per property over the kinds that carry it. A record is
  # late when it is still unresolved past its own `deadline_ms`, or past `@live_ms` since its last write when it
  # has none, plus the sweep grace. Unresolved: a request not final; a wanted half the seen half has not answered
  # at its version (no seen, seen below it, or seen `pending`); a watch past its deadline with no end state.
  # `(proxy)` marks a property about a display or a UI whose record is only the delivery under it.
  @live [
    {"CopyConverges", "G", ~w(copy_check), "hub copy check not answered at its version"},
    {"DisplayCurrent", "L", ~w(page), "page record not answered at its version (proxy)"},
    {"SendsDelivered", "D1", ~w(message), "message not delivered or failed"},
    {"PageSaysDelivered", "D1", ~w(message), "message the page shows never resolved (proxy)"},
    {"CfgConverges", "B", ~w(session_settings topic_settings), "settings not applied at their version"},
    {"OneRelease", "A", ~w(release), "machine not running the wanted release"},
    {"GrantConverges", "C", ~w(grant), "grant not applied at its version"},
    {"SessionRuns", "E", ~w(session_run), "session run want not applied"},
    {"LandsRecorded", "E", ~w(land), "land not final"},
    {"NoLostLand", "E", ~w(land), "land neither merged nor failed with a reason"},
    {"RequestsResolve", "0", :all, "request not final"},
    {"ManagerSeesOutcome", "D2", ~w(wake), "outcome wake never delivered"},
    {"CardResolves", "D2", ~w(ask_answer adhoc), "ask or its card never resolved"},
    {"TuiWorks", "D2", ~w(message), "message sent from the TUI never resolved (proxy)"},
    {"CloseStopsAll", "E", ~w(session_run topic_home), "closing topic: a stop or the home end not answered"},
    {"QuarantineCleared", "A", ~w(sandbox), "sandbox want not answered (quarantine never cleared)"},
    {"ChildRuns", "E", ~w(spawn), "spawn not final"},
    {"TaskResolves", "F", ~w(task), "task not final"},
    {"ScheduleFires", "F", ~w(schedule), "schedule want not answered"},
    {"PruneDone", "E", ~w(prune), "prune not final"},
    {"MovedRuns", "H", ~w(topic_move topic_home), "move not final or new home not running"},
    {"WatchResolves", "J", ~w(watch), "watch past its deadline with no end state"},
    {"TuiCurrent", "D2", ~w(message), "message the TUI shows never resolved (proxy)"}
  ]
  @live_ms 30 * 60_000
  @live_kinds Map.new(@live, fn {prop, _, kinds, _} -> {prop, kinds} end)

  @doc "The check table: one entry per property, in display order (safety, then liveness with `source: :liveness`)."
  def checks do
    Enum.map(@props, fn {prop, lane, source, kinds, doc} ->
      %{prop: prop, lane: lane, source: source, kinds: kinds, doc: doc}
    end) ++
      Enum.map(@live, fn {prop, lane, kinds, doc} ->
        %{prop: prop, lane: lane, source: :liveness, kinds: kinds, doc: doc}
      end)
  end

  @doc "Property names."
  def props, do: Enum.map(@props, &elem(&1, 0)) ++ Enum.map(@live, &elem(&1, 0))

  # ---------------------------------------------------------------------------------------------------------------
  # pure checks

  @doc """
  Violations of every record check over `recs` (the records of one store). `ctx`: `:store` (id shown in samples),
  `:now` (ms), `:memo` (final requests seen by an earlier pass, see `final_memo/3`).
  """
  @spec check(String.t(), [Record.t()], map()) :: [violation()]
  def check(prop, recs, ctx \\ %{})

  def check("SeenNotAboveWanted", recs, ctx), do: seen_not_above(recs, ctx)
  def check("FinalNeverChanges", recs, ctx), do: final_never_changes(recs, ctx)

  def check("DeadlineHasReason", recs, ctx) do
    now = Map.get(ctx, :now, System.system_time(:millisecond))
    late = fn r -> is_integer(r.deadline_ms) and r.deadline_ms + Map.get(ctx, :grace_ms, @grace_ms) < now end
    {wanted, seen} = halves(recs)
    seen = Map.new(seen, &{{&1.kind, &1.id}, &1})

    reqs =
      for r <- requests(recs), not Record.final?(r), late.(r), blank?(r.reason) do
        v("DeadlineHasReason", ctx, r, "#{r.state} #{div(now - r.deadline_ms, 1000)} s past deadline, no reason")
      end

    wants =
      for {key, w} <- wanted, w.state == "active", late.(w), s <- [seen[key]], behind_without_reason?(s, w) do
        v(
          "DeadlineHasReason",
          ctx,
          w,
          "v#{w.version} #{div(now - w.deadline_ms, 1000)} s past deadline, no seen reason"
        )
      end

    reqs ++ wants
  end

  def check("EffectKeyOnce", recs, ctx), do: dup_effects("EffectKeyOnce", recs, ctx, :all)

  def check("ValidShape", recs, ctx) do
    Enum.flat_map(recs, fn r ->
      case Record.validate(r) do
        {:ok, _} -> []
        {:error, cause} -> [v("ValidShape", ctx, r, "invalid: #{inspect(cause)}")]
      end
    end)
  end

  def check("CopyFromHome", recs, ctx) do
    for s <- seen(recs, "copy_check"), num(s.data["extra"]) > 0 do
      v("CopyFromHome", ctx, s, "#{s.data["extra"]} copy rows not in home")
    end
  end

  def check("CopyIsPrefix", recs, ctx) do
    for s <- seen(recs, "copy_check"), s.data["prefix"] == false, s.state != "degraded" do
      v("CopyIsPrefix", ctx, s, "copy differs from home at #{s.data["home_seq"] || "?"}")
    end
  end

  def check("NoDupRows", recs, ctx) do
    for s <- seen(recs, "copy_check"), num(s.data["dups"]) > 0, do: v("NoDupRows", ctx, s, "#{s.data["dups"]} dup rows")
  end

  def check("AtMostOnceToModel", recs, ctx) do
    for r <- requests(recs, "message"), num(r.data["model_got"]) > 1 do
      v("AtMostOnceToModel", ctx, r, "model got it #{r.data["model_got"]} times")
    end
  end

  def check("StatusTruthful", recs, ctx) do
    for r <- requests(recs, "message"), r.state == "done", r.data["model_got"] == 0 do
      v("StatusTruthful", ctx, r, "done, model never got it")
    end
  end

  def check("NotSentMeansNotSent", recs, ctx) do
    for r <- requests(recs, "message"), r.state == "failed", num(r.data["model_got"]) > 0 do
      v("NotSentMeansNotSent", ctx, r, "failed, model got it")
    end
  end

  def check("SingleDaemon", recs, ctx) do
    for s <- seen(recs, "session_run"),
        num(s.data["daemons"]) > 1,
        do: v("SingleDaemon", ctx, s, "#{s.data["daemons"]} daemons")
  end

  def check("CrashLoopBounded", recs, ctx) do
    for s <- seen(recs, "sandbox"), num(s.data["fail_starts"]) > @qmax do
      v("CrashLoopBounded", ctx, s, "#{s.data["fail_starts"]} failed starts > #{@qmax}")
    end
  end

  def check("OneInstallEach", recs, ctx) do
    for s <- seen(recs, "release"), {ver, n} <- installs(s.data["installs"]), num(n) > 1 do
      v("OneInstallEach", ctx, s, "#{ver} installed #{n} times")
    end
  end

  def check("NoBootRefusal", recs, ctx) do
    for r <- requests(recs), r.state == "failed", refusal?(r.reason), do: v("NoBootRefusal", ctx, r, r.reason)
  end

  def check("NoUnauthorizedRun", recs, ctx) do
    for r <- requests(recs),
        spec <- List.wrap(Kinds.get(r.kind)),
        role <- [Record.role(r.writer)],
        role not in spec.deciders and role not in spec.owners do
      v("NoUnauthorizedRun", ctx, r, "written by #{r.writer}")
    end
  end

  def check("OneMergeEach", recs, ctx), do: dup_effects("OneMergeEach", recs, ctx, ~w(land))
  def check("OneRunEach", recs, ctx), do: dup_effects("OneRunEach", recs, ctx, ~w(prune))
  def check("OnceEach", recs, ctx), do: dup_effects("OnceEach", recs, ctx, ~w(ask_answer wake message))
  def check("NoSilentRun", recs, ctx), do: no_silent_run(recs, ctx)

  def check("OneLive", recs, ctx), do: one_live(recs, ctx)

  def check("GrantWithinWanted", recs, ctx) do
    {wanted, _} = halves(recs)

    for s <- seen(recs, "grant"), w <- List.wrap(wanted[{s.kind, s.id}]), d <- List.wrap(grant_diff(s, w)) do
      v("GrantWithinWanted", ctx, s, d)
    end
  end

  def check("OneHome", recs, ctx) do
    for s <- seen(recs, "topic_home"), homes <- [List.wrap(s.data["running_on"])], length(homes) > 1 do
      v("OneHome", ctx, s, "running on #{Enum.join(homes, ", ")}")
    end
  end

  # a typed job watch's done re-read from its stored last check (`Polianka.Watches.Monitor.false_done/1`)
  def check("NoFalseDone", recs, ctx) do
    for s <- seen(recs, "watch"), s.state == "done", why = WatchMonitor.false_done(s.data), why != nil do
      v("NoFalseDone", ctx, s, why)
    end
  end

  def check(prop, recs, ctx) when is_map_key(@live_kinds, prop),
    do: late(prop, Map.fetch!(@live_kinds, prop), recs, ctx)

  def check(_prop, _recs, _ctx), do: []

  defp seen_not_above(recs, ctx) do
    {wanted, seen} = halves(recs)

    Enum.flat_map(seen, fn s ->
      case wanted[{s.kind, s.id}] do
        nil ->
          [v("SeenNotAboveWanted", ctx, s, "seen without wanted")]

        w when s.seen_version > w.version ->
          [v("SeenNotAboveWanted", ctx, s, "seen v#{s.seen_version} > wanted v#{w.version}")]

        _ ->
          []
      end
    end)
  end

  defp final_never_changes(recs, ctx) do
    memo = Map.get(ctx, :memo, %{})
    sid = Map.get(ctx, :store)

    Enum.flat_map(requests(recs), fn r ->
      case memo[{sid, r.kind, r.id}] do
        nil -> []
        {state, _} when r.state != state -> [v("FinalNeverChanges", ctx, r, "final #{state} became #{r.state}")]
        {_, hash} -> if final_hash(r) == hash, do: [], else: [v("FinalNeverChanges", ctx, r, "final request changed")]
      end
    end)
  end

  @doc """
  Violations across stores: a topic seen running by two machines (OneHome), counted from each store's own
  `topic_home` seen with state `running`. `per_store` is `[{store_id, recs}]`.
  """
  def check_across(per_store) do
    per_store
    |> Enum.flat_map(fn {sid, recs} ->
      for s <- seen(recs, "topic_home"), s.state == "running", do: {s.id, sid, s}
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.flat_map(fn
      {id, [_, _ | _] = hits} ->
        where = hits |> Enum.map(&elem(&1, 2).writer) |> Enum.uniq()

        if length(where) > 1 do
          Enum.map(hits, fn {_, sid, s} ->
            v("OneHome", %{store: sid}, s, "#{id} running on #{Enum.join(where, ", ")}")
          end)
        else
          []
        end

      _ ->
        []
    end)
  end

  @doc "Every record-check violation over `recs` (one store)."
  @spec violations([Record.t()] | term(), map()) :: [violation()]
  def violations(recs_or_store, ctx \\ %{})

  def violations(recs, ctx) when is_list(recs) do
    for %{prop: p, source: :records} <- checks(), x <- safe_check(p, recs, ctx), do: x
  end

  def violations(store, ctx), do: violations(Store.list(store), Map.put_new(ctx, :store, Store.store_id(store)))

  @doc "Liveness violations of `recs` (deadline monitors, see `@live`): shown on the page, never blocking a switch."
  def late(recs, ctx \\ %{}) when is_list(recs) do
    for %{prop: p, source: :liveness} <- checks(), x <- safe_check(p, recs, ctx), do: x
  end

  # One check crashing (a record whose data is not a map, a field of an odd type) counts as one violation of that
  # check instead of taking every other monitor down with it.
  defp safe_check(prop, recs, ctx) do
    check(prop, recs, ctx)
  rescue
    e -> [crashed(prop, ctx, Exception.message(e))]
  catch
    kind, cause -> [crashed(prop, ctx, "#{kind}: #{inspect(cause, limit: 5)}")]
  end

  defp crashed(prop, ctx, cause),
    do: %{prop: prop, store: Map.get(ctx, :store), topic: nil, kind: nil, id: nil, detail: "check crashed: " <> cause}

  @doc "Raises (an ExUnit-friendly error) when any record check is nonzero for `store` (gate 2, 3 and 5 helper)."
  def assert_zero(store_or_recs, ctx \\ %{}) do
    case violations(store_or_recs, ctx) do
      [] -> :ok
      vs -> raise "monitors nonzero: " <> Enum.map_join(vs, "; ", &"#{&1.prop} #{&1.kind}:#{&1.id} #{&1.detail}")
    end
  end

  @doc "Memo of final requests in `recs` (fed to the next pass as `ctx.memo` for FinalNeverChanges)."
  def final_memo(recs, store_id, memo \\ %{}) do
    Enum.reduce(requests(recs), memo, fn r, acc ->
      if Record.final?(r), do: Map.put_new(acc, {store_id, r.kind, r.id}, {r.state, final_hash(r)}), else: acc
    end)
  end

  # ---------------------------------------------------------------------------------------------------------------
  # pass

  @doc """
  One pass over `opts[:stores]` (default: the hub store and every open topic store). Returns
  `%{at, rows, stores, machines, quarantined, memo}`: `rows` one per property `%{prop, lane, source, status,
  count, breaches, samples, doc}`.

  Options: `:stores`, `:now`, `:memo`, `:window_ms` (breach window, default 24 h), `:home` (`:topic` on a topic
  node: check only the records of the kinds the node is the home of).
  """
  def run(opts \\ []) do
    now = Keyword.get(opts, :now, System.system_time(:millisecond))
    memo = Keyword.get(opts, :memo, %{})
    stores = Keyword.get_lazy(opts, :stores, &default_stores/0)
    read = Enum.map(stores, &(&1 |> read_store() |> only_home(opts[:home])))
    ok = for {:ok, sid, recs} <- read, do: {sid, recs}
    machines = Enum.flat_map(ok, fn {sid, recs} -> machine_reports(sid, recs) end)
    breaches = Log.counts(Keyword.get(opts, :window_ms, 86_400_000), now)

    %{
      at: now,
      rows: rows(ok, found(ok, now, memo), breaches, machines, stores != [] and ok == []),
      stores: Enum.map(read, &store_row/1),
      machines: machines,
      quarantined: quarantined(ok),
      memo: Enum.reduce(ok, memo, fn {sid, recs}, acc -> final_memo(recs, sid, acc) end)
    }
  end

  defp quarantined(ok), do: Enum.flat_map(ok, fn {sid, recs} -> quarantined(sid, recs) end)

  defp found(ok, now, memo) do
    across =
      try do
        check_across(ok)
      rescue
        e -> [crashed("OneHome", %{}, Exception.message(e))]
      end

    Enum.flat_map(ok, fn {sid, recs} ->
      ctx = %{store: sid, now: now, memo: memo}
      violations(recs, ctx) ++ late(recs, ctx)
    end) ++ across
  end

  defp rows(ok, found, breaches, machines, all_unreadable) do
    kinds = ok |> Enum.flat_map(fn {_, recs} -> Enum.map(recs, & &1.kind) end) |> MapSet.new()
    by_prop = Enum.group_by(found, & &1.prop)
    remote = Enum.reduce(machines, %{}, fn m, acc -> Map.merge(acc, m.counts, fn _, a, b -> a + b end) end)
    watched = Enum.reduce(machines, watched(), &MapSet.union(&2, MapSet.new(&1.watched)))

    Enum.map(checks(), fn c ->
      vs = Map.get(by_prop, c.prop, [])
      b = Map.get(breaches, c.prop, 0)
      count = length(vs) + b + Map.get(remote, c.prop, 0)
      status = status(c, count, kinds, all_unreadable, MapSet.member?(watched, c.prop))
      # every {kind, topic} a violation touched, so blocking/3 never depends on the truncated samples
      hits = vs |> Enum.map(&{&1.kind, &1.topic}) |> Enum.uniq()
      Map.merge(c, %{status: status, count: count, breaches: b, samples: Enum.take(vs, @samples), hits: hits})
    end)
  end

  @doc "Properties whose status is `:nonzero` in `result`."
  def nonzero(result), do: for(%{status: :nonzero, prop: p} <- result.rows, do: p)

  @doc """
  True when a monitor touching `kind` is nonzero in `result` (default: the server's last result) for `topic`
  (nil = any topic): the kind's own lane's monitors, the generic checks with a sample of that kind, and any
  monitor with a sample of that kind.
  """
  def blocking?(kind, topic \\ nil, result \\ nil) do
    blocking(kind, topic, result || current()) != []
  end

  @doc "Names of the nonzero properties touching `kind` (see `blocking?/3`)."
  def blocking(kind, topic, nil), do: blocking(kind, topic, %{rows: []})

  def blocking(kind, topic, result) do
    lane = (Kinds.get(kind) || %{})[:lane]

    for %{status: :nonzero} = row <- result.rows,
        Map.get(row, :source) != :liveness,
        touches?(row, kind, lane, topic),
        do: row.prop
  end

  @doc "The server's last result, or nil before the first pass."
  def current, do: Polianka.Records.Monitors.Server.result()

  @doc """
  Report a breach: a moment the owning lane detected (and handled) that violates `prop`. Emits telemetry
  `[:polianka, :records, :breach]` and counts it (kept 3 days in `<data_dir>/monitors.log` of the node's
  `Monitors.Server`; off the hub the server's `report/3` carries the counts into a `monitor` record). Never raises
  and never blocks on the file.
  """
  def breach(prop, topic, meta \\ %{}) when is_binary(prop) do
    Polianka.Safe.run(
      :records_breach,
      fn ->
        watch([prop])
        :telemetry.execute([:polianka, :records, :breach], %{count: 1}, %{prop: prop, topic: topic, meta: meta})
        Log.add(prop, topic, meta)
      end,
      :ok
    )
  end

  @doc """
  Declare that this node's code watches the `:breach`/`:cards` properties `props` (call at boot where the detecting
  code lives). A breach row nobody watches shows `:no_data`, never a green zero.
  """
  def watch(props) do
    have = watched()
    new = MapSet.union(have, MapSet.new(props))
    if new != have, do: :persistent_term.put({__MODULE__, :watched}, new)
    :ok
  end

  @doc "Properties declared watched on this node (`watch/1`, or any `breach/3` call)."
  def watched, do: :persistent_term.get({__MODULE__, :watched}, MapSet.new())

  @doc false
  def unwatch_all, do: :persistent_term.erase({__MODULE__, :watched})

  @doc """
  Machine side (answers I Q5): write this pass's counts as the seen half of `monitor:<owner>` in `store`
  (the hub's wanted half reaches the machine store through the G6 copy). Returns the `Store.see` result.
  """
  def report(store, owner, result) do
    case Store.get(store, "monitor", owner, "wanted") do
      nil ->
        {:error, :no_wanted}

      w ->
        counts = for %{count: n, prop: p} <- result.rows, n > 0, into: %{}, do: {p, n}
        state = if counts == %{}, do: "ok", else: "nonzero"
        at = Map.get_lazy(result, :at, fn -> System.system_time(:millisecond) end)
        data = %{"counts" => counts, "at" => at, "watched" => Enum.sort(watched())}
        old = Store.get(store, "monitor", owner, "seen")

        # an unchanged pass writes nothing, so the link does not push a row a minute per node
        if same_report?(old, w.version, state, data),
          do: {:ok, old},
          else:
            Store.see(store, owner, "monitor", owner, %{
              seen_version: w.version,
              state: state,
              data: data,
              reason: "pass"
            })
    end
  end

  defp same_report?(%Record{seen_version: v, state: st, data: d}, v, st, data),
    do: Map.delete(d, "at") == Map.delete(data, "at")

  defp same_report?(_old, _v, _state, _data), do: false

  @doc "Hub side: want a `monitor:<owner>` record so the machine `owner` (e.g. `machine:h1`) reports into it."
  def want_report(store, owner) do
    case Store.get(store, "monitor", owner, "wanted") do
      nil -> Store.want(store, "hub", "monitor", owner, %{owner: owner, data: %{}})
      w -> {:ok, w}
    end
  end

  # ---------------------------------------------------------------------------------------------------------------

  defp status(_c, count, _kinds, _unr, _watched) when count > 0, do: :nonzero

  defp status(%{source: s}, _count, _kinds, _unr, watched) when s in [:breach, :cards],
    do: if(watched, do: :zero, else: :no_data)

  defp status(_c, _count, _kinds, true, _watched), do: :unreadable
  defp status(%{kinds: :all}, _count, kinds, _unr, _w), do: if(MapSet.size(kinds) == 0, do: :no_data, else: :zero)

  defp status(%{kinds: ks}, _count, kinds, _unr, _w),
    do: if(Enum.any?(ks, &MapSet.member?(kinds, &1)), do: :zero, else: :no_data)

  # `hits` is every {kind, topic} of the row's violations (not just the samples); a row with no hits (breaches,
  # machine counts, a crashed check) touches its own lane's kinds on any topic.
  defp touches?(row, kind, lane, topic) do
    hits = Map.get(row, :hits) || Enum.map(row.samples, &{&1.kind, &1.topic})
    on_topic = fn t -> topic == nil or t in [topic, nil] end
    own = row.lane == lane or (is_list(row.kinds) and kind in row.kinds)
    own_hit = hits == [] or Enum.any?(hits, fn {_, t} -> on_topic.(t) end)
    (own and own_hit) or Enum.any?(hits, fn {k, t} -> k in [kind, nil] and on_topic.(t) end)
  end

  defp read_store(store) do
    sid = Store.store_id(store)

    try do
      {:ok, sid, Store.list(store)}
    rescue
      e -> {:error, sid, Exception.message(e)}
    catch
      :exit, cause -> {:error, sid, inspect(cause, limit: 5)}
    end
  end

  # a topic node checks only the kinds it is the home of: the hub checks its own records (and their copies on the
  # node) itself, so a node report never counts a hub record twice
  defp only_home({:ok, sid, recs}, home) when is_atom(home) and home != nil,
    do: {:ok, sid, Enum.filter(recs, &match?(%{home: ^home}, Kinds.get(&1.kind)))}

  defp only_home(read, _home), do: read

  defp store_row({:ok, sid, recs}), do: %{id: sid, status: :ok, records: length(recs)}
  defp store_row({:error, sid, cause}), do: %{id: sid, status: :unreadable, error: String.slice(cause, 0, 200)}

  defp machine_reports(sid, recs) do
    for s <- seen(recs, "monitor") do
      counts = for {p, n} <- map(s.data["counts"]), is_integer(n), into: %{}, do: {p, n}
      watched = for p <- List.wrap(s.data["watched"]), is_binary(p), do: p
      %{store: sid, owner: s.id, state: s.state, at: s.data["at"], counts: counts, watched: watched}
    end
  end

  defp quarantined(sid, recs) do
    for %Record{half: "seen", state: "quarantined"} = s <- recs,
        do: %{store: sid, kind: s.kind, id: s.id, topic: s.topic, reason: s.reason}
  end

  defp default_stores do
    hub = if Process.whereis(Polianka.EventStore), do: [Polianka.EventStore], else: []

    topics =
      if Process.whereis(Polianka.Topic.StoreRegistry) do
        Registry.select(Polianka.Topic.StoreRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}])
        |> Enum.sort()
        |> Enum.map(&Polianka.Topic.Stores.via/1)
      else
        []
      end

    hub ++ topics
  end

  # `data` is whatever the row's JSON decoded to; a list or a number reads as an empty map here (ValidShape
  # reports the record itself)
  defp halves(recs) do
    wanted = for %Record{half: "wanted"} = w <- recs, into: %{}, do: {{w.kind, w.id}, %{w | data: map(w.data)}}
    {wanted, for(%Record{half: "seen"} = s <- recs, do: %{s | data: map(s.data)})}
  end

  defp seen(recs, kind), do: for(%Record{half: "seen", kind: ^kind} = s <- recs, do: %{s | data: map(s.data)})
  defp requests(recs), do: for(%Record{half: "request"} = r <- recs, do: %{r | data: map(r.data)})

  defp map(m) when is_map(m), do: m
  defp map(_), do: %{}

  defp blank?(r), do: not is_binary(r) or String.trim(r) == ""

  defp behind_without_reason?(nil, _w), do: true
  defp behind_without_reason?(s, w), do: is_integer(s.seen_version) and s.seen_version < w.version and blank?(s.reason)
  defp requests(recs, kind), do: Enum.filter(requests(recs), &(&1.kind == kind))

  defp dup_effects(prop, recs, ctx, kinds) do
    requests(recs)
    |> Enum.filter(
      &((kinds == :all or &1.kind in kinds) and &1.state != "cancelled" and is_binary(&1.data["effect_key"]))
    )
    |> Enum.group_by(&{&1.kind, &1.data["effect_key"]})
    |> Enum.flat_map(fn
      {{_, key}, [_, _ | _] = rs} -> Enum.map(rs, &v(prop, ctx, &1, "effect_key #{key} on #{length(rs)} requests"))
      _ -> []
    end)
  end

  defp grant_diff(s, w) do
    wd = map(w.data)

    cond do
      s.seen_version > w.version ->
        "seen v#{s.seen_version} > wanted v#{w.version}"

      s.seen_version == w.version and is_binary(s.data["state"]) and is_binary(wd["state"]) and
          s.data["state"] != wd["state"] ->
        "applied #{s.data["state"]}, wanted #{wd["state"]}"

      true ->
        nil
    end
  end

  defp late(prop, kinds, recs, ctx) do
    {now, due, late?} = clock(ctx)
    of? = fn r -> kinds == :all or r.kind in kinds end
    {wanted, seen} = halves(recs)
    seen = Map.new(seen, &{{&1.kind, &1.id}, &1})
    secs = fn r -> div(now - due.(r), 1000) end

    reqs =
      for r <- requests(recs),
          of?.(r),
          not Record.final?(r),
          late?.(r),
          do: v(prop, ctx, r, "#{r.state} #{secs.(r)} s past due")

    wants =
      for {key, w} <- wanted, kinds != :all, of?.(w), late_want?(w, seen[key], late?, now) do
        v(prop, ctx, w, "v#{w.version} #{w.state} unanswered #{secs.(w)} s past due")
      end

    reqs ++ wants
  end

  # `{now, due, late?}`: a record is due at its deadline, else `live_ms` after its last write, late past due + grace
  defp clock(ctx) do
    now = Map.get(ctx, :now) || System.system_time(:millisecond)
    bound = Map.get(ctx, :live_ms, @live_ms)
    grace = Map.get(ctx, :grace_ms, @grace_ms)
    due = fn r -> if is_integer(r.deadline_ms), do: r.deadline_ms, else: (r.updated_ms || 0) + bound end
    {now, due, fn r -> due.(r) + grace < now end}
  end

  # a watch resolves when it ends (its seen half pending until then), and only its deadline makes it late
  defp late_want?(%Record{kind: "watch"} = w, s, _late?, now),
    do: w.state == "active" and is_integer(w.deadline_ms) and w.deadline_ms < now and not watch_ended?(s)

  defp late_want?(w, s, late?, _now), do: late?.(w) and not answered?(w, s)

  defp watch_ended?(nil), do: false
  defp watch_ended?(s), do: WatchMonitor.ended?(%{state: s.state, data: s.data})

  defp answered?(_w, nil), do: false
  defp answered?(w, s), do: is_integer(s.seen_version) and s.seen_version >= w.version and s.state != "pending"

  defp installs(m), do: Map.to_list(map(m))

  defp refusal?(reason) when is_binary(reason), do: String.contains?(String.downcase(reason), ["no route", "refused"])
  defp refusal?(_), do: false

  defp num(n) when is_integer(n), do: n
  defp num(_), do: 0

  defp final_hash(r), do: :erlang.phash2({r.state, r.data, r.reason})

  defp v(prop, ctx, r, detail),
    do: %{prop: prop, store: Map.get(ctx, :store), topic: r.topic, kind: r.kind, id: r.id, detail: detail}

  # a silent run is allowed, a silent run nobody named is not: past `action_silent_min` the reconciler writes
  # "no output since ..." (or the run ends)
  defp no_silent_run(recs, ctx) do
    now = Map.get(ctx, :now) || System.system_time(:millisecond)
    limit = Polianka.Records.Requests.Action.silent_ms()

    for r <- requests(recs, "action"),
        r.state == "running",
        last = r.data["last_output_ms"] || r.data["started_ms"],
        is_integer(last) and now - last > limit,
        not String.starts_with?(r.reason || "", "no output since") do
      v("NoSilentRun", ctx, r, "no output for #{div(now - last, 60_000)} min and no reason")
    end
  end

  defp one_live(recs, ctx) do
    requests(recs, "land")
    |> Enum.filter(&(&1.state == "running"))
    |> Enum.group_by(&(&1.data["repo"] || &1.topic))
    |> Enum.flat_map(fn
      {repo, [_, _ | _] = rs} -> Enum.map(rs, &v("OneLive", ctx, &1, "#{length(rs)} lands running on #{repo}"))
      _ -> []
    end)
  end
end
