defmodule Polianka.Records.Settings do
  @moduledoc """
  Lane B: the `session_settings` and `topic_settings` record kinds (model, effort, access, pace, plan, autonomy;
  per-topic settings). Spec issue row 6: a session must not run a turn on a model or effort it was not asked for,
  and a pick made while a session starts is never lost.

  The switch (`Polianka.Records.Switch`, per kind and topic) decides the path:

    * `"old"`: the edge works as before; the hooks here only read the (cached) switch.
    * `"shadow"`: the old path runs and decides. For a model pick and a topic settings patch, `around/4` compares
      what the old path left (row, topic settings) with what the command asked for (`Polianka.Records.Shadow`).
    * `"new"`: a model or thinking pick, from any path (op, rpc op, synchronous rpc), is only a wanted record
      (`pick/5`): no row write, no send. The runner (`Polianka.Records.Settings.Reconciler`) stores it on the row
      and sends it to the harness, reads back what the harness runs and writes that as seen. A write of access,
      settings or autonomy to a session row (commands and internal writers alike, `row_written/3`) is a wanted
      record too; the reconciler checks the row against it and writes back what differs. A topic settings patch
      is a wanted record with the patched keys. On a connect the prompt hold goes to the runner (`on_connected/4`):
      the session takes no prompt until seen names the wanted version for this connect (the epoch).

  Writers (build answers G2): a web or CLI pick is `"lili"`, a manager's `"manager:<sid>"`, everything automatic
  `"hub"`. The reconciler owns as `"node:<topic>"`.
  """

  require Logger

  alias Polianka.Edge.Runtime.{Mirror, Util}
  alias Polianka.Records.{Store, Switch}

  @session_kind "session_settings"
  @topic_kind "topic_settings"
  @table :polianka_records_settings_live
  @ctx :polianka_records_settings_cmd
  @applying :polianka_records_settings_applying

  @model_ops ~w(set_model set_thinking_level)
  @access_ops ~w(set_access auto_add set_settings set_mode)
  @session_ops @model_ops ++ @access_ops ++ ~w(set_autonomy)
  @topic_ops ~w(topic_settings set_autonomy)
  @topic_keys ~w(llm_ranking auto_approve_starts auto_relaunch project_roots specs_to_manager approval_mode)
  @row_keys ~w(access settings autonomy)
  @model_keys ~w(model thinking)

  @doc "Ops that are settings record writes."
  def ops, do: Enum.uniq(@session_ops ++ @topic_ops)

  @doc "Topic settings keys a record may carry (the op's keys, plus `watches_paused` for lane J)."
  def topic_keys, do: @topic_keys ++ ~w(watches_paused)

  @doc "Session row keys a record may carry."
  def session_keys, do: @model_keys ++ ["picked_at" | @row_keys]

  @doc "The runner's registered name (one per topic node)."
  def runner, do: Polianka.Records.Settings.Runner

  @doc """
  The records store for `topic`: `config :polianka, Polianka.Records.Settings, store: ...` in tests, else where the
  topic's events live (`Polianka.Topic.Store.name/1`: the core store on the hub, `topic.db` on a topic node, which
  runs no `Polianka.EventStore`).
  """
  def store(topic), do: conf(:store, nil) || Polianka.Topic.Store.name(topic)

  @doc "The edge server the reconciler reaches the topic through (`edge:` in tests)."
  def edge, do: conf(:edge, Polianka.Edge.Runtime)

  @doc false
  def conf(key, default), do: Keyword.get(Polianka.Config.module_opts(__MODULE__), key, default)

  @doc """
  Mode for `kind` on `topic`; any failure reading the switch counts as `"old"`. The switch is read at most once per
  `mode_ttl_ms` (default 1 s) per kind and topic; a rollback (`:records_rollback`) is seen at once.
  """
  def mode(kind, topic) when is_binary(topic) do
    if Switch.rollback?(), do: "old", else: cached_mode(kind, topic, conf(:mode_ttl_ms, 1_000))
  catch
    k, r -> Polianka.Safe.fallback(:settings_mode, k, r, "old")
  end

  def mode(_kind, _topic), do: "old"

  defp cached_mode(kind, topic, ttl) when ttl > 0 do
    key = {:mode, kind, topic}
    t = now()

    case :ets.lookup(table(), key) do
      [{_, m, at}] when t - at < ttl ->
        m

      _ ->
        m = Switch.mode(store(topic), kind, topic)
        :ets.insert(table(), {key, m, t})
        m
    end
  end

  defp cached_mode(kind, topic, _ttl), do: Switch.mode(store(topic), kind, topic)

  # ---- the command hook ---------------------------------------------------------------------------------------

  @doc """
  Run an edge command `fun` (returns `{reply, st}`) for `op`. The reply and state are the command's. In shadow mode
  a model pick or a topic patch is compared afterwards; in new mode a topic patch is recorded afterwards, and the
  command's writer is known to the row hook while it runs.
  """
  def around(op, c, st, fun) do
    topic = Map.get(st, :topic)

    if op in @session_ops or op in @topic_ops do
      modes = %{@session_kind => mode(@session_kind, topic), @topic_kind => mode(@topic_kind, topic)}

      if modes[@session_kind] == "old" and modes[@topic_kind] == "old" do
        fun.()
      else
        prev = Process.put(@ctx, {writer(c), op})

        try do
          {reply, st2} = res = fun.()
          safe(fn -> after_cmd(op, c, reply, st2, topic, modes) end)
          res
        after
          if prev, do: Process.put(@ctx, prev), else: Process.delete(@ctx)
        end
      end
    else
      fun.()
    end
  end

  defp safe(f) do
    f.()
  rescue
    e -> Logger.warning("records settings: #{Exception.message(e)}")
  catch
    k, r -> Logger.warning("records settings: #{inspect({k, r}, limit: 10)}")
  end

  defp after_cmd(op, c, %{"accepted" => true} = reply, st, topic, modes) do
    case target(op, c, reply, st, topic) do
      {kind, id, observed, asked} ->
        case modes[kind] do
          "shadow" -> Polianka.Records.Shadow.run(kind, topic, observed, fn -> asked end, normalize: &norm/1)
          "new" when kind == @topic_kind -> record_topic(id, writer(c), asked, topic_now(st, id), op)
          _ -> :ok
        end

      nil ->
        :ok
    end
  end

  defp after_cmd(_op, _c, _reply, _st, _topic, _modes), do: :ok

  # all of a topic's settings now (a first record backfills them)
  defp topic_now(st, t) do
    settings = Map.get(Map.get(st, :topic_settings) || %{}, t) || %{}
    auto = get_in(Map.get(st, :autonomy) || %{}, ["topics", t])
    settings |> Map.take(@topic_keys) |> then(&if(auto, do: Map.put(&1, "autonomy", auto), else: &1))
  end

  @doc false
  # {kind, record id, what the old path left, what the command asked for}: only where the command states the value
  # (a model pick, a topic patch, a topic autonomy level). Other session ops are recorded by `row_written/3`.
  def target(op, c, reply, st, topic)

  def target("topic_settings", c, %{"topic" => t}, st, topic) when t == topic do
    observed = Map.get(Map.get(st, :topic_settings, %{}), t, %{})
    patch = get_in(c, ["args", "patch"]) || c["patch"] || %{}
    asked = Map.take(patch, @topic_keys)
    {@topic_kind, t, Map.take(observed, Map.keys(asked)), asked}
  end

  def target("set_autonomy", _c, %{"topic" => t} = reply, st, topic)
      when t == topic and not is_map_key(reply, "session") do
    observed = %{"autonomy" => get_in(Map.get(st, :autonomy) || %{}, ["topics", t])}
    {@topic_kind, t, observed, %{"autonomy" => reply["level"] || observed["autonomy"]}}
  end

  def target(op, c, reply, st, _topic) when op in @model_ops do
    sid = sid_of(c, reply)
    row = if sid, do: Mirror.row(st, sid)

    if is_map(row) do
      observed = Map.take(row, @model_keys)
      {@session_kind, sid, observed, Map.merge(observed, asked(op, c))}
    end
  end

  def target(_op, _c, _reply, _st, _topic), do: nil

  defp sid_of(c, reply),
    do: c["session"] || c["node"] || get_in(c, ["args", "node"]) || get_in(c, ["rpc", "session"]) || reply["session"]

  # what the command asked for, in its own terms
  defp asked("set_model", c) do
    case get_in(c, ["args", "model"]) || c["model"] || c["modelId"] do
      m when is_binary(m) -> %{"model" => m}
      %{"modelId" => id} -> %{"model" => id}
      _ -> %{}
    end
  end

  defp asked("set_thinking_level", c) do
    case get_in(c, ["args", "level"]) || c["level"] do
      l when is_binary(l) -> %{"thinking" => l}
      _ -> %{}
    end
  end

  # spellings of one model compare equal (claude/x, anthropic/x, claude:x, x)
  defp norm(%{"model" => m} = f) when is_binary(m), do: %{f | "model" => m |> String.split(["/", ":"]) |> List.last()}
  defp norm(f), do: f

  @doc "Record writer for a command's actor (build answers G2)."
  def writer(c) do
    case c["actor"] do
      a when a in [nil, "human", "lili", "cli", "web"] ->
        "lili"

      "manager" ->
        case c["by"] || c["from"] || c["manager"] || c["sid"] do
          m when is_binary(m) and m != "" -> "manager:" <> m
          _ -> "hub"
        end

      _ ->
        "hub"
    end
  end

  # ---- the writes ---------------------------------------------------------------------------------------------

  @doc "Write a wanted half (`merge:` the fields). Returns the store result; a session record queues the runner."
  def record(kind, id, topic, writer, fields, reason) do
    res =
      Store.want(store(topic), writer, kind, id,
        topic: topic,
        owner: Switch.owner(topic),
        merge: fields,
        reason: reason
      )

    case res do
      {:ok, _} ->
        enqueue({kind, id})
        res

      e ->
        Logger.warning("records settings: #{kind} #{id} want failed: #{inspect(e, limit: 10)}")
        e
    end
  end

  @doc """
  A topic settings write (the `topic_settings` op in new mode; lane J's `watches_paused`). The first record of a
  topic also carries the rest of its current settings (`current`), so the record describes the whole topic.
  """
  def record_topic(topic, writer, patch, current \\ %{}, reason \\ "topic_settings") do
    fields =
      case safe_get(@topic_kind, topic, topic) do
        nil -> Map.merge(current, patch)
        _ -> patch
      end

    record(@topic_kind, topic, topic, writer, Map.take(fields, topic_keys() ++ ["autonomy"]), reason)
  end

  @doc "Lane J: pause or resume a topic's watches (a `topic_settings` record; the reconciler applies it)."
  def pause_watches(topic, writer, paused?) when is_boolean(paused?),
    do: record_topic(topic, writer, %{"watches_paused" => paused?}, %{}, "watches_paused")

  @doc """
  A model / thinking pick (`Polianka.Edge.Runtime.Models.record_choice/4`, every pick path ends there). New mode:
  `{:handled, reply}` after the wanted record is written; the row and the harness are the runner's. Else `:pass`.
  """
  def pick(st, c, sid, row, choice) do
    topic = Map.get(st, :topic)

    if is_map(row) and choice != %{} and mode(@session_kind, topic) == "new" do
      fields = Map.put(choice, "picked_at", System.system_time(:microsecond))
      w = ctx_writer() || writer(c)

      case record(@session_kind, sid, topic, w, fields, c["op"] || "pick") do
        {:ok, rec} ->
          if row["status"] in ~w(starting live), do: gate(sid, Map.get(rec, :version), @session_kind, topic)

          {:handled,
           Util.ok(
             reject_nil(%{
               "session" => sid,
               "applies" => if(row["status"] in ~w(starting live), do: "now", else: "next_start"),
               "model" => choice["model"],
               "level" => choice["thinking"],
               "record_version" => Map.get(rec, :version)
             })
           )}

        e ->
          {:handled, Util.err("pick not recorded: #{inspect(e, limit: 5)}")}
      end
    else
      :pass
    end
  end

  @doc "A synchronous model / thinking rpc (`r`, see `Polianka.Edge.Runtime.Roots.sync_rpc/1`) in new mode: run it as a pick."
  def record_switch?(st, %{"type" => t}) when t in @model_ops, do: mode(@session_kind, Map.get(st, :topic)) == "new"
  def record_switch?(_st, _r), do: false

  @doc """
  A session row write (`Polianka.Edge.Runtime.Ops.update/3`). New mode: access, settings or autonomy in it are a
  wanted record (writer: the running command's, else `"hub"`). The reconciler's own writes are not recorded.
  """
  def row_written(st, sid, attrs) when is_map(attrs) do
    fields = Map.take(attrs, @row_keys)

    if fields != %{} and Process.get(@applying) != true do
      topic = Map.get(st, :topic)

      if mode(@session_kind, topic) == "new" do
        {w, op} = Process.get(@ctx) || {"hub", "row"}
        safe(fn -> record(@session_kind, sid, topic, w, fields, op) end)
      end
    end

    :ok
  end

  def row_written(_st, _sid, _attrs), do: :ok

  defp ctx_writer do
    case Process.get(@ctx) do
      {w, _} -> w
      _ -> nil
    end
  end

  @doc "Run `fun.(st)` (returns `{result, st}`) in the topic edge, as the reconciler: its row writes are not wants."
  def in_edge(topic, fun) do
    Polianka.Edge.TopicEdge.run_st_in(edge(), topic, fn st ->
      Process.put(@applying, true)

      try do
        fun.(st)
      after
        Process.delete(@applying)
      end
    end)
  end

  defp enqueue(key) do
    case Process.whereis(runner()) do
      pid when is_pid(pid) -> send(pid, {:enqueue, key})
      _ -> :ok
    end
  end

  # ---- the connect gate ---------------------------------------------------------------------------------------

  @doc """
  A session connected (`Polianka.Edge.Runtime.Models.on_connected/4`). New mode with the runner up: the prompt hold
  goes to the runner, `:handled` (a session without a record gets one from its row first, writer `"hub"`, reason
  `"backfill"`). Otherwise `:pass` and the old check runs.
  """
  def on_connected(st, m, sid, hold) do
    topic = Map.get(st, :topic)

    with "new" <- mode(@session_kind, topic),
         pid when is_pid(pid) <- Process.whereis(runner()),
         %{} = row <- Mirror.row(st, sid),
         true <- backfilled?(sid, topic, row) do
      put_live(sid, %{m: m, hold: hold, epoch: epoch(hold), at: now(), topic: topic, logged: false})
      send(pid, {:enqueue, {@session_kind, sid}})
      :handled
    else
      _ -> :pass
    end
  end

  defp backfilled?(sid, topic, row) do
    case safe_get(@session_kind, sid, topic) do
      %{} ->
        true

      nil ->
        match?({:ok, _}, record(@session_kind, sid, topic, "hub", Map.take(row, @model_keys ++ @row_keys), "backfill"))
    end
  end

  defp safe_get(kind, id, topic) do
    Store.get(store(topic), kind, id, "wanted")
  catch
    k, r -> Polianka.Safe.fallback(:settings_safe_get, k, r, nil)
  end

  defp epoch({_pid, ref}), do: inspect(ref)
  defp epoch(nil), do: "connect-#{System.unique_integer([:positive])}"
  defp epoch(other), do: inspect(other)

  @doc """
  The hold timer fired for `ref`: keep holding while the runner is up and works on this connect (re-queued each
  time). Past four hold periods the session is still held and an error is logged once: a wrong-model turn is never
  the fallback. With the runner down the old path releases.
  """
  def keep_hold?(sid, ref) do
    with %{hold: {_, ^ref}} = e <- live(sid),
         pid when is_pid(pid) <- Process.whereis(runner()) do
      if mode(@session_kind, e.topic) == "new",
        do: send(pid, {:enqueue, {@session_kind, sid}}),
        else: hand_over(sid, e)

      if not e.logged and now() - e.at >= 4 * Polianka.Config.get(:model_hold_ms) do
        Logger.error(
          "records settings: session #{sid} still held, its model / effort is not confirmed (see its seen record)"
        )

        put_live(sid, %{e | logged: true})
      end

      true
    else
      _ -> false
    end
  rescue
    e -> Polianka.Safe.fallback(:settings_keep_hold, :error, e, false)
  end

  @doc "The connect the runner still has to answer for `sid`, or nil."
  def live(sid) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@table, sid) do
          [{_, e}] -> e
          [] -> nil
        end
    end
  end

  @doc "Forget a connect (if it is still `entry`'s) and release its hold: the session takes prompts again."
  def done(sid, entry) do
    case live(sid) do
      %{hold: h} when h == entry.hold -> :ets.delete(table(), sid)
      _ -> :ok
    end

    case entry do
      %{hold: {pid, ref}} when is_pid(pid) -> send(pid, {:model_hold_done, ref})
      _ -> :ok
    end
  end

  @doc """
  The switch left `"new"` while a connect of `sid` was held: forget it and give the connect to the old check (the
  runtime gets the connect again; `on_connected/4` now passes). Without a runtime the hold is released.
  """
  def hand_over(sid, entry) do
    case live(sid) do
      %{hold: h} when h == entry.hold -> :ets.delete(table(), sid)
      _ -> :ok
    end

    case {Polianka.Edge.Runtime.HostDeps.rt(sid), entry} do
      {pid, %{hold: {_, _} = hold}} when is_pid(pid) -> GenServer.cast(pid, {:host_connected, sid, :records, hold})
      _ -> done(sid, entry)
    end
  end

  @doc """
  A pick on a starting or live session (new mode): hold its delivery until seen names `version` ok. Set before the
  pick replies, so a prompt sent right after it waits (`Polianka.Session.Server.Delivery.model_hold?/1`). A gate the
  runner already answered is lifted at once.
  """
  def gate(sid, version, kind \\ @session_kind, topic \\ nil) when is_integer(version) do
    old = gate_version(sid)
    v = max(version, old || 0)
    :ets.insert(table(), {{:gate, sid}, v})
    # the hold clock (`gate_age/1`) starts with the first gate and again with each newer pick
    if old == nil or v > old, do: :ets.insert(table(), {{:gate_at, sid}, now()})

    case Store.get(store(topic), kind, sid, "seen") do
      %{state: "ok", seen_version: s} when is_integer(s) and s >= v -> ungate(sid, s)
      _ -> :ok
    end
  rescue
    e -> Polianka.Safe.fallback(:settings_gate, :error, e, :ok)
  end

  @doc "Is delivery of `sid` held on a pick? False once the runner is gone (the old path's behaviour)."
  def gated?(sid) do
    cond do
      gate_version(sid) == nil ->
        false

      is_pid(Process.whereis(runner())) ->
        true

      true ->
        # delivery opens on a pick nobody confirmed: a turn may run on stale settings (monitor NoWrongModelTurn)
        Polianka.Records.Monitors.breach("NoWrongModelTurn", nil, %{session: sid, why: "runner down, gate dropped"})
        ungate(sid, :all)
        false
    end
  rescue
    e -> Polianka.Safe.fallback(:settings_gated, :error, e, false)
  end

  @doc "Seen names `seen_version` ok (or `:all`: the switch left new, the record ended): lift the gate it covers."
  def ungate(sid, seen_version) do
    case gate_version(sid) do
      v when is_integer(v) and (seen_version == :all or v <= seen_version) ->
        :ets.delete_object(table(), {{:gate, sid}, v})
        :ets.delete(table(), {:gate_at, sid})
        if pid = GenServer.whereis(Polianka.Session.Server.via(sid)), do: send(pid, :records_gate_done)
        :ok

      _ ->
        :ok
    end
  rescue
    e -> Polianka.Safe.fallback(:settings_ungate, :error, e, :ok)
  end

  @doc "Milliseconds since delivery of `sid` was gated on its newest pick, or nil when it is not gated."
  def gate_age(sid) do
    with v when is_integer(v) <- gate_version(sid),
         [{_, at}] <- :ets.lookup(@table, {:gate_at, sid}) do
      now() - at
    else
      _ -> nil
    end
  rescue
    e -> Polianka.Safe.fallback(:settings_gate_age, :error, e, nil)
  end

  defp gate_version(sid) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@table, {:gate, sid}) do
          [{_, v}] -> v
          [] -> nil
        end
    end
  end

  defp put_live(sid, e), do: :ets.insert(table(), {sid, e})

  defp now, do: System.monotonic_time(:millisecond)

  defp reject_nil(m), do: m |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()

  defp table do
    case :ets.whereis(@table) do
      :undefined -> start_table()
      _ -> @table
    end
  end

  # The table outlives the edge, the runner and the caller: it is owned by a supervised Agent under Polianka.Aux,
  # started on first use with a fixed child id (two racing first callers cannot create two owners).
  defp start_table do
    spec = %{
      id: __MODULE__.TableOwner,
      start: {Agent, :start_link, [fn -> :ets.new(@table, [:named_table, :public, :set, read_concurrency: true]) end]}
    }

    _ = Supervisor.start_child(Polianka.Aux, spec)
    @table
  end
end
