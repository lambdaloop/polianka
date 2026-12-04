defmodule Polianka.Migrate.Window do
  @moduledoc """
  The migration window: preflight, freeze, close, drain, then export, flip, smoke boot and thaw, and the abort
  path. A failure before the flip deletes this epoch's export; a failure after it gives every owner back to `live`
  (`Rollback.unwind/3`) while the hub is still frozen, then thaws. `later_fun` replaces the data plane (export to
  thaw) in tests of the control plane.

  Order matters: the whole hub is frozen BEFORE any session is closed (a closed topic can not come back), the
  closes go through `Live.close/1` (the supervisor stop path with cause `migration_window`, never a kill), the
  drain waits until the edge outbox is acked and each topic's last seq stood still for two reads, then the writer
  is sealed and the final `head_seq` of every topic is recorded.

  The catalog window row is written BEFORE the journal line of every step, so after a crash the row says where
  the run stopped. `resume/1` continues from that state; `abort/2` marks the row `aborted` and thaws.

  Options: `store`, `live` (module), `journal` (opts for `Journal.open/2`), `epoch`, `close_ms` (60 s per topic),
  `drain_ms` (30 s per topic), `poll_ms`, `preflight` (opts for `Preflight`), `wait_ms`, `later_fun`.
  """
  alias Polianka.EventStore.LockHolders
  alias Polianka.Migrate.{Export, Fault, Flip, Freeze, Journal, Live, Preflight, Rollback, RollbackUse, Smoke}
  alias Polianka.Topic.Owner
  alias Polianka.TopicLink.Catalog

  @open ~w(frozen closing draining exporting flipped smoke rolling_back)
  @before_flip ~w(preflight frozen closing draining)
  @steps [:freeze, :close, :drain]
  @data_steps [:export, :flip, :smoke, :thaw]
  @resume_from %{
    "preflight" => :freeze,
    "frozen" => :close,
    "closing" => :close,
    "draining" => :drain,
    "exporting" => :export,
    "flipped" => :smoke,
    "smoke" => :smoke
  }
  @data_states ~w(exporting flipped smoke)
  @use_steps [:r_freeze, :r_stop, :r_catch_up, :r_restore, :r_flip]

  @doc "Run a whole window. `{:ok, summary}` or `{:error, reason}` (the window is then aborted and thawed)."
  def run(opts) do
    store = Keyword.get(opts, :store, Polianka.EventStore)

    case Catalog.window_get(store) do
      %{"state" => s} when s in @open -> {:error, {:window_open, s}}
      prev -> start(ctx(opts, ((prev || %{})["epoch"] || 0) + 1))
    end
  end

  @doc "Continue an interrupted window from the state its catalog row records."
  def resume(opts) do
    store = Keyword.get(opts, :store, Polianka.EventStore)

    case Catalog.window_get(store) do
      %{"state" => s, "epoch" => epoch} when is_map_key(@resume_from, s) ->
        ctx = ctx(opts, epoch)
        Freeze.restore(store)
        note(ctx, s, :resume, nil, "resuming from #{s}")
        go(ctx, Enum.drop_while(steps(ctx), &(&1 != @resume_from[s])))

      %{"state" => s} ->
        {:error, {:cannot_resume, s}}

      _ ->
        {:error, :no_window}
    end
  end

  @doc "Roll back a window that has not flipped any owner yet: abort it and thaw. Later states belong to the rollback after use."
  def rollback(opts) do
    store = Keyword.get(opts, :store, Polianka.EventStore)

    case Catalog.window_get(store) do
      %{"state" => s, "epoch" => epoch} when s in @before_flip ->
        ctx = ctx(opts, epoch)
        Freeze.restore(store)
        abort(ctx, :operator_rollback)
        :ok

      %{"state" => s, "epoch" => epoch} = row when s in @data_states ->
        ctx = ctx(opts, epoch)
        Freeze.restore(store)

        with :ok <- Rollback.unwind(Export.opts(ctx), s, heads(row)) do
          if s == "exporting", do: abort(ctx, :operator_rollback)
          :ok
        end

      %{"state" => s, "epoch" => epoch} when s in ["done", "rolling_back"] ->
        ctx = ctx(opts, epoch)
        Freeze.restore(store)
        rollback_use(ctx)

      %{"state" => "rolled_back"} ->
        :ok

      %{"state" => s} ->
        {:error, {:cannot_rollback, s}}

      _ ->
        {:error, :no_window}
    end
  end

  @doc "Mark the window aborted, thaw the hub and journal why."
  def abort(ctx, reason) do
    row = Catalog.window_get(ctx.store) || %{}
    row = row |> Map.put_new("epoch", ctx.epoch) |> Map.put("state", "aborted") |> Map.put("reason", inspect(reason))
    :ok = Catalog.window_put(ctx.store, row)
    Freeze.thaw(ctx.store)
    Journal.event(ctx.j, :abort, nil, "aborted: #{inspect(reason)}", %{"reason" => inspect(reason)})
    Journal.sync(ctx.j)
    {:error, reason}
  end

  @doc "The window row and the tail of its journal."
  def status(opts \\ []) do
    store = Keyword.get(opts, :store, Polianka.EventStore)
    row = Catalog.window_get(store)
    tail = if row, do: Journal.tail(row["epoch"], opts[:tail] || 10, opts[:journal] || []), else: []
    %{window: row, tail: tail}
  end

  @doc "What a window would do now: the preflight verdict only, nothing is written or changed."
  def dry_run(opts), do: Preflight.run(Keyword.merge(opts[:preflight] || [], live: Keyword.get(opts, :live, Live)))

  # -- internals

  defp ctx(opts, epoch) do
    %{
      store: Keyword.get(opts, :store, Polianka.EventStore),
      live: Keyword.get(opts, :live, Live),
      epoch: opts[:epoch] || epoch,
      j: Journal.open(opts[:epoch] || epoch, opts[:journal] || []),
      o: opts
    }
  end

  defp start(ctx) do
    Journal.event(ctx.j, :preflight, nil, "window #{ctx.epoch} starts")

    with :ok <- Fault.hit("before:preflight"),
         :ok <- preflight(ctx),
         :ok <-
           put(ctx, "preflight", %{
             "phase" => "preflight",
             "epoch" => ctx.epoch,
             "since_ms" => System.os_time(:millisecond)
           }),
         :ok <- Fault.hit("after:preflight") do
      go(ctx, steps(ctx))
    else
      {:error, reason} -> abort(ctx, reason)
    end
  end

  defp preflight(ctx) do
    po = Keyword.merge(ctx.o[:preflight] || [], live: ctx.live, store: ctx.store)
    res = if ctx.o[:wait_ms], do: Preflight.wait(po, ctx.o[:wait_ms]), else: Preflight.run(po)

    for n <- Preflight.notes(res), do: Journal.event(ctx.j, :preflight, nil, "note: " <> n)

    if res.ok? do
      Journal.event(ctx.j, :preflight, nil, "preflight clean: #{length(res.topics)} topic(s)")
    else
      lines = Preflight.lines(res)
      for l <- lines, do: Journal.event(ctx.j, :preflight, nil, l)
      {:error, {:preflight, lines}}
    end
  end

  defp go(ctx, steps) do
    result = Enum.reduce_while(steps, :ok, fn step, :ok -> run_step(ctx, step) end)

    case result do
      :ok -> {:ok, summary(ctx)}
      {:error, reason} -> fail(ctx, reason)
    end
  end

  # the window ran and its nodes were used: take back what only they hold (RollbackUse), a step at a time
  defp rollback_use(ctx) do
    Journal.event(ctx.j, :rollback, nil, "rollback after use starts")

    case Enum.reduce_while(@use_steps, :ok, fn step, :ok -> run_step(ctx, step) end) do
      :ok ->
        Journal.event(ctx.j, :rollback, nil, "rolled back: every topic is live again")
        Journal.sync(ctx.j)

      {:error, reason} ->
        Journal.event(ctx.j, :rollback, nil, "rollback stopped, run it again: #{inspect(reason)}")
        Journal.sync(ctx.j)
        {:error, reason}
    end
  end

  defp steps(ctx), do: @steps ++ if(ctx.o[:later_fun], do: [:later], else: @data_steps)

  defp run_step(ctx, step) do
    t0 = System.monotonic_time(:millisecond)

    with :ok <- Fault.hit("before:#{step}"),
         :ok <- apply_step(ctx, step),
         :ok <- phase_ms(ctx, step, System.monotonic_time(:millisecond) - t0),
         :ok <- Fault.hit("after:#{step}") do
      Journal.sync(ctx.j)
      {:cont, :ok}
    else
      {:error, _} = e -> {:halt, e}
    end
  end

  defp apply_step(ctx, :freeze), do: freeze(ctx)
  defp apply_step(ctx, :close), do: close(ctx)
  defp apply_step(ctx, :drain), do: drain(ctx)
  defp apply_step(ctx, :export), do: export(ctx)
  defp apply_step(ctx, :flip), do: flip(ctx)
  defp apply_step(ctx, :smoke), do: smoke(ctx)
  defp apply_step(ctx, :thaw), do: thaw(ctx)
  defp apply_step(ctx, :r_freeze), do: RollbackUse.freeze(ctx)
  defp apply_step(ctx, :r_stop), do: RollbackUse.stop(ctx)
  defp apply_step(ctx, :r_catch_up), do: RollbackUse.catch_up(ctx)
  defp apply_step(ctx, :r_restore), do: RollbackUse.restore(ctx)
  defp apply_step(ctx, :r_flip), do: RollbackUse.flip(ctx)
  defp apply_step(ctx, :later), do: (ctx.o[:later_fun] || fn _ -> {:error, :not_built} end).(ctx)

  defp export(ctx) do
    o = Export.opts(ctx)
    put(ctx, "exporting", %{"phase" => "export"})

    with {:ok, entries} <- Export.run(o, ctx.live.topics()) do
      steps = Map.new(entries, fn {t, e} -> {t, %{"step" => "exported", "events" => e["events"]}} end)
      put(ctx, "exporting", %{"topics" => steps})

      for {t, e} <- entries,
          do:
            Journal.event(ctx.j, :export, t, "exported #{e["events"]} events", %{
              "events" => e["events"],
              "blobs" => e["blobs"]
            })

      note(ctx, "exporting", :export, nil, "#{map_size(entries)} topic(s) exported and verified")
    end
  end

  defp flip(ctx) do
    topics = ctx.live.topics()

    with :ok <- Flip.run(Export.opts(ctx), topics),
         do: note(ctx, "flipped", :flip, nil, "owners flipped to their topic nodes (#{length(topics)} topic(s))")
  end

  defp smoke(ctx) do
    put(ctx, "smoke", %{"phase" => "smoke"})

    with :ok <- Smoke.run(Export.opts(ctx), ctx.live.topics(), heads(Catalog.window_get(ctx.store))),
         do: note(ctx, "smoke", :smoke, nil, "smoke boot ok")
  end

  defp thaw(ctx) do
    note(ctx, "done", :thaw, nil, "unfreezing")
    Freeze.thaw(ctx.store)
    table(ctx)
    held(ctx)
  end

  # Last check: nothing but each topic's own node holds its topic.db. The data steps are done, so a holder is
  # reported (journal and summary), never rolled back.
  defp held(ctx) do
    o = Export.opts(ctx)

    lines =
      for {t, h} <- LockHolders.foreign(o.topics_dir, holders_fun: ctx.o[:holders_fun]),
          do: "#{t}: #{LockHolders.describe(h)}"

    for l <- lines, do: Journal.event(ctx.j, :done, nil, "topic.db held by " <> l)
    if lines == [], do: :ok, else: put(ctx, "done", %{"held" => lines})
  end

  defp table(ctx) do
    row = Catalog.window_get(ctx.store) || %{}
    ms = System.os_time(:millisecond) - (row["since_ms"] || 0)

    for {t, v} <- row["topics"] || %{},
        do: Journal.event(ctx.j, :done, t, "events=#{v["events"]} head_seq=#{v["head_seq"]}", v)

    Journal.event(ctx.j, :done, nil, "window #{ctx.epoch} done in #{div(ms, 1000)} s", %{
      "window_ms" => ms,
      "phase_ms" => row["phase_ms"]
    })
  end

  defp phase_ms(ctx, step, ms) do
    row = Catalog.window_get(ctx.store) || %{}

    Catalog.window_put(
      ctx.store,
      Map.update(row, "phase_ms", %{to_string(step) => ms}, &Map.put(&1, to_string(step), ms))
    )
  end

  defp heads(row), do: Map.new((row || %{})["topics"] || %{}, fn {t, v} -> {t, v["head_seq"]} end)

  # a failed phase: undo what it left (export before the flip, owners after it), then abort and thaw
  defp fail(ctx, reason) do
    row = Catalog.window_get(ctx.store) || %{}

    if ctx.o[:keep] && match?({:smoke_failed, _}, reason) do
      put(ctx, "smoke", %{"reason" => inspect(reason)})
      Journal.event(ctx.j, :smoke, nil, "failed at smoke, kept frozen: #{inspect(reason)}")
      Journal.sync(ctx.j)
      {:error, reason}
    else
      undone = Rollback.unwind(Export.opts(ctx), row["state"], heads(row))
      Journal.event(ctx.j, :abort, nil, "undo: #{inspect(undone)}")
      abort(ctx, reason)
    end
  end

  defp freeze(ctx) do
    row = Catalog.window_get(ctx.store) || %{}
    topics = ctx.live.topics()

    with :ok <- Freeze.freeze(ctx.store, ctx.epoch, Map.put(row, "phase", "freeze")),
         [] <- Enum.reject(topics, &ctx.live.attach_refused?(&1)) do
      note(ctx, "frozen", :freeze, nil, "hub frozen: every start path refuses (#{length(topics)} topic(s))")
    else
      [_ | _] = open -> {:error, {:freeze_not_confirmed, open}}
      {:error, _} = e -> e
    end
  end

  defp close(ctx) do
    put(ctx, "closing", %{"phase" => "close"})
    topics = ctx.live.topics()

    with :ok <- each(topics, fn t -> with :ok <- Fault.hit("topic:close:#{t}"), do: ctx.live.close(t) end),
         :ok <- each(topics, &wait_closed(ctx, &1)) do
      note(ctx, "closing", :close, nil, "all sessions stopped")
    end
  end

  defp wait_closed(ctx, topic) do
    budget = ctx.o[:close_ms] || 60_000

    case until(fn -> running(ctx, topic) == [] end, budget, ctx.o[:poll_ms] || 500) do
      :ok ->
        Journal.event(ctx.j, :close, topic, "closed")

      :timeout ->
        left = running(ctx, topic)
        Journal.event(ctx.j, :close, topic, "still running: #{Enum.join(left, ", ")}", %{"sessions" => left})
        {:error, {:close_timeout, topic, left}}
    end
  end

  defp running(ctx, topic) do
    for s <- ctx.live.sessions(topic), s["status"] in Live.live_states(), do: "#{s["id"]} (#{s["status"]})"
  end

  defp drain(ctx) do
    put(ctx, "draining", %{"phase" => "drain"})
    topics = ctx.live.topics()

    with :ok <- each(topics, &settle(ctx, &1)),
         :ok <- Freeze.seal(ctx.store) do
      heads = Map.new(topics, &{&1, ctx.live.head_seq(&1)})
      put(ctx, "draining", %{"topics" => Map.new(heads, fn {t, h} -> {t, %{"step" => "drained", "head_seq" => h}} end)})
      note(ctx, "draining", :drain, nil, "drained and sealed, head_seq recorded for #{map_size(heads)} topic(s)")
    end
  end

  defp settle(ctx, topic) do
    poll = ctx.o[:stable_ms] || 250
    ok = fn -> ctx.live.outbox_pending() == 0 and stable?(ctx, topic, poll) end

    case until(ok, ctx.o[:drain_ms] || 30_000, poll) do
      :ok -> Journal.event(ctx.j, :drain, topic, "drained at #{ctx.live.head_seq(topic)}")
      :timeout -> {:error, {:drain_timeout, topic}}
    end
  end

  defp stable?(ctx, topic, gap) do
    a = ctx.live.head_seq(topic)

    receive do
    after
      gap -> ctx.live.head_seq(topic) == a
    end
  end

  # -- helpers

  defp each(list, fun) do
    Enum.reduce_while(list, :ok, fn x, :ok ->
      case fun.(x) do
        :ok -> {:cont, :ok}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp until(fun, budget_ms, poll_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll(fun, deadline, poll_ms)
  end

  defp poll(fun, deadline, poll_ms) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      true ->
        receive do
        after
          poll_ms -> poll(fun, deadline, poll_ms)
        end
    end
  end

  defp put(ctx, state, fields) do
    row = Catalog.window_get(ctx.store) || %{}
    topics = merge_topics(row["topics"], fields["topics"])
    Catalog.window_put(ctx.store, row |> Map.merge(fields) |> Map.put("state", state) |> Map.put("topics", topics))
  end

  defp merge_topics(old, nil), do: old
  defp merge_topics(old, new), do: Map.merge(old || %{}, new, fn _t, a, b -> Map.merge(a, b) end)

  defp note(ctx, state, phase, topic, msg, kv \\ %{}) do
    put(ctx, state, %{})
    Journal.event(ctx.j, phase, topic, msg, kv)
  end

  defp summary(ctx) do
    row = Catalog.window_get(ctx.store) || %{}

    %{
      epoch: ctx.epoch,
      state: row["state"],
      topics: row["topics"] || %{},
      window_ms: System.os_time(:millisecond) - (row["since_ms"] || 0),
      frozen?: Owner.window() != nil,
      held: row["held"] || []
    }
  end
end
