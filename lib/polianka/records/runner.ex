defmodule Polianka.Records.Runner do
  @moduledoc """
  Runs one `Polianka.Records.Reconciler` against one `Polianka.Records.Store` (spec c10 sections 2 and 3).

  * **Pull by cursor.** It reads "records of my kinds owned by me after cursor N" with `Store.since/4` on start, on
    every hint (`Store.subscribe/1`) and on a timer (`pull_ms`), so a lost hint is repaired by the next timer pull.
    The cursor is kept in the reader's store (`cursor_store`, default the same store) under `reader` and only moves
    past a record once the pass for it has finished, so a restart resumes exactly where the work stopped.
  * **Changed first** (rule 6). Pulled keys go to the changed queue; the periodic sweep (`sweep_ms`, keys from the
    reconciler's optional `keys/1` or every owned open record in the store) goes to a second queue that runs only
    when no changed key waits.
  * **In-flight memory** (rule 5). A key never runs twice at once; a newer version pulled while it runs makes it run
    again right after. Seen records (our own writes) and final requests do not start passes.
  * **Crashes** (rule 9). A pass that raises, exits, returns a bad result or outlives `run_timeout_ms` is a crash:
    seen state `"error"` with the reason (previous `seen_version`, so waiters keep waiting) and a retry after
    `retry_ms`. After `max_crashes` crashes in a row of one key it writes seen `"quarantined"` at the wanted
    version with the last error (a request is moved to `"failed"` with it) and stops retrying that key until a new
    wanted version arrives. Other keys keep running.

  Options: `:store` (required), `:reconciler` (module, required), `:owner` (writer identity of the owner, required),
  `:kinds` (required), `:state` (passed to the callbacks), `:name`, `:reader` (cursor name), `:cursor_store`,
  `:pull_ms` (5_000), `:sweep_ms` (60_000, `:infinity` turns it off), `:sweep_on_start` (true), `:retry_ms` (1_000),
  `:pending_ms` (5_000), `:run_timeout_ms` (60_000), `:max_crashes` (3), `:max_concurrency` (8), `:limit` (500),
  `:hint_filter` (`fn seq -> boolean end`, test hook to drop hints).
  """

  use GenServer

  require Logger

  alias Polianka.Records.{Kinds, Reconciler, Record, Store}

  # data keys of the durable crash count: the count and the version it belongs to (seen.data for a wanted record,
  # the request's own data for a request)
  @crashes "runner_crashes"
  @crashes_v "runner_crashes_v"

  @defaults [
    pull_ms: 5_000,
    sweep_ms: 60_000,
    sweep_on_start: true,
    retry_ms: 1_000,
    pending_ms: 5_000,
    run_timeout_ms: 60_000,
    max_crashes: 3,
    max_concurrency: 8,
    limit: 500,
    hint_filter: nil,
    state: nil,
    cursor_store: nil,
    reader: nil
  ]

  def start_link(opts) do
    gen_opts = if opts[:name], do: [name: opts[:name]], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  def child_spec(opts),
    do: %{id: opts[:name] || {__MODULE__, opts[:owner], opts[:kinds]}, start: {__MODULE__, :start_link, [opts]}}

  # pull and sweep only queue and start passes (each pass runs in its own linked process), so the reply is quick
  @call_ms 5_000

  @doc "Pull now (as on a hint)."
  def pull(runner), do: GenServer.call(runner, :pull, @call_ms)

  @doc "Queue a full sweep now."
  def sweep(runner), do: GenServer.call(runner, :sweep, @call_ms)

  @doc "Introspection for tests and monitors: queue sizes, running keys, crash counts, cursor."
  def info(runner), do: GenServer.call(runner, :info, @call_ms)

  @impl true
  def init(opts) do
    o = Keyword.merge(@defaults, opts)
    store = Keyword.fetch!(o, :store)
    kinds = Keyword.fetch!(o, :kinds)
    owner = Keyword.fetch!(o, :owner)
    source = Store.store_id(store)
    cursor_store = o[:cursor_store] || store
    reader = o[:reader] || "runner:#{owner}:#{Enum.join(Enum.sort(kinds), ",")}"
    Process.flag(:trap_exit, true)
    send(self(), :subscribe)

    cursor = Store.cursor(cursor_store, reader, source)

    s = %{
      o: Map.new(o),
      mod: Keyword.fetch!(o, :reconciler),
      store: store,
      kinds: kinds,
      owner: owner,
      source: source,
      cursor_store: cursor_store,
      reader: reader,
      pulled: cursor,
      saved: cursor,
      outstanding: %{},
      changed: {:queue.new(), MapSet.new()},
      swept: {:queue.new(), MapSet.new()},
      running: %{},
      crashes: %{},
      parent: parent()
    }

    send(self(), :pull_timer)
    if o[:sweep_on_start], do: send(self(), :sweep_timer), else: schedule(:sweep_timer, o[:sweep_ms])
    {:ok, s}
  end

  @impl true
  def handle_call(:pull, _from, s), do: {:reply, :ok, s |> do_pull() |> drain()}
  def handle_call(:sweep, _from, s), do: {:reply, :ok, s |> do_sweep() |> drain()}

  def handle_call(:info, _from, s) do
    {:reply,
     %{
       cursor: s.saved,
       pulled: s.pulled,
       running: Map.keys(s.running),
       changed: MapSet.to_list(elem(s.changed, 1)),
       swept: MapSet.to_list(elem(s.swept, 1)),
       crashes: s.crashes
     }, s}
  end

  @impl true
  def handle_info({:records_hint, _source, seq}, s) do
    filter = s.o.hint_filter

    if seq > s.pulled and (filter == nil or filter.(seq)),
      do: {:noreply, s |> do_pull() |> drain()},
      else: {:noreply, s}
  end

  # Subscribe (again): PubSub may be down or restarting; retry, then pull what the missing hints would have said.
  def handle_info(:subscribe, s) do
    case Store.subscribe(s.source) do
      :ok ->
        {:noreply, s |> do_pull() |> drain()}

      _ ->
        schedule(:subscribe, Polianka.PubSubSafe.retry_ms())
        {:noreply, s}
    end
  end

  def handle_info(:pull_timer, s) do
    schedule(:pull_timer, s.o.pull_ms)
    {:noreply, s |> do_pull() |> drain()}
  end

  def handle_info(:sweep_timer, s) do
    schedule(:sweep_timer, s.o.sweep_ms)
    {:noreply, s |> do_sweep() |> drain()}
  end

  def handle_info({:enqueue, key}, s), do: {:noreply, s |> enqueue(:changed, key) |> drain()}

  def handle_info({:run_timeout, key, pid}, s) do
    case s.running do
      %{^key => %{pid: ^pid}} ->
        Process.unlink(pid)
        Process.exit(pid, :kill)
        {:noreply, s |> crashed(key, "timed out after #{s.o.run_timeout_ms} ms") |> drain()}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:EXIT, pid, reason}, s) do
    case Enum.find(s.running, fn {_k, r} -> r.pid == pid end) do
      nil when pid == s.parent ->
        {:stop, reason, s}

      # a linked PubSub partition went away: the subscription went with it
      nil ->
        send(self(), :subscribe)
        {:noreply, s}

      {key, _} ->
        s =
          case reason do
            {:runner_done, outcome} -> done(s, key, outcome)
            other -> crashed(s, key, Exception.format_exit(other))
          end

        {:noreply, drain(s)}
    end
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # Pull every owned record of our kinds after the cursor; our own seen writes advance it but start nothing.
  defp do_pull(s) do
    {recs, next} = Store.since(s.store, s.pulled, [kinds: s.kinds, owner: s.owner], s.o.limit)

    s =
      Enum.reduce(recs, %{s | pulled: next}, fn
        %Record{half: "seen"}, acc ->
          acc

        # our own crash note on a request: the retry is already scheduled
        %Record{half: "request", version: v, data: %{@crashes_v => v}}, acc ->
          acc

        %Record{} = r, acc ->
          key = {r.kind, r.id}
          acc = %{acc | outstanding: Map.put(acc.outstanding, key, r.seq)}
          if r.half == "wanted", do: clear_crashes(acc, key), else: acc
      end)

    s =
      Enum.reduce(recs, s, fn r, acc ->
        if r.half == "seen" or crash_note?(r), do: acc, else: enqueue(acc, :changed, {r.kind, r.id})
      end)

    s = save_cursor(s)
    if length(recs) >= s.o.limit, do: do_pull(s), else: s
  end

  defp do_sweep(s) do
    # a reconciler module not loaded yet (interactive code loading) would otherwise look like it has no keys/1
    keys =
      if Code.ensure_loaded?(s.mod) and function_exported?(s.mod, :keys, 1) do
        s.mod.keys(s.o.state)
      else
        for r <- Store.list(s.store, kinds: s.kinds, owner: s.owner),
            r.half == "wanted" or (r.half == "request" and not Record.final?(r)),
            do: {r.kind, r.id}
      end

    Enum.reduce(keys, s, &enqueue(&2, :swept, &1))
  end

  defp enqueue(s, which, key) do
    {q, set} = Map.fetch!(s, which)

    cond do
      Map.has_key?(s.running, key) -> s
      MapSet.member?(elem(s.changed, 1), key) -> s
      MapSet.member?(set, key) -> s
      true -> Map.put(s, which, {:queue.in(key, q), MapSet.put(set, key)})
    end
  end

  # Start passes while there is room: changed keys first, then the sweep.
  defp drain(s) do
    if map_size(s.running) >= s.o.max_concurrency do
      s
    else
      case take(s) do
        nil -> s
        {key, s} -> s |> start(key) |> drain()
      end
    end
  end

  defp take(s) do
    with :none <- take_from(s, :changed), do: take_from(s, :swept)
  end

  defp take_from(s, which) do
    {q, set} = Map.fetch!(s, which)

    case :queue.out(q) do
      {:empty, _} -> if which == :changed, do: :none, else: nil
      {{:value, key}, q} -> {key, Map.put(s, which, {q, MapSet.delete(set, key)})}
    end
  end

  defp start(s, key) do
    item = load(s, key)

    if skip?(s, item) do
      finished(s, key, Map.get(s.outstanding, key))
    else
      ctx = %{store: s.store, writer: s.owner, key: key}
      mod = s.mod
      st = s.o.state
      pid = spawn_link(fn -> exit({:runner_done, pass(mod, key, item, st, ctx)}) end)
      if s.o.run_timeout_ms != :infinity, do: Process.send_after(self(), {:run_timeout, key, pid}, s.o.run_timeout_ms)
      run = %{pid: pid, taken: Map.get(s.outstanding, key)}
      %{s | running: Map.put(s.running, key, run)}
    end
  end

  defp pass(mod, key, item, st, ctx) do
    actual = mod.fetch(key, st)
    result = mod.reconcile(item, actual, st)

    case mod.finish(item, result, ctx) do
      {:ok, _} = ok ->
        {result, ok}

      err ->
        if Reconciler.benign?(err), do: {result, err}, else: exit({:finish_rejected, err})
    end
  end

  defp load(s, {kind, id}) do
    case Kinds.get(kind) do
      %{shape: :request} -> Store.get(s.store, kind, id, "request")
      _ -> Store.pair(s.store, kind, id)
    end
  end

  # Nothing to do: gone, not ours, final, or quarantined at the current wanted version.
  defp skip?(_s, nil), do: true
  defp skip?(_s, %{wanted: nil}), do: true
  defp skip?(s, %Record{half: "request"} = r), do: r.owner != s.owner or Record.final?(r)

  defp skip?(s, %{wanted: w, seen: seen}) do
    w.owner != s.owner or
      (seen != nil and seen.seen_version == w.version and
         (seen.state == "quarantined" or (Record.ending?(w) and seen.state == "gone")))
  end

  defp done(s, key, {result, _write}) do
    run = Map.fetch!(s.running, key)
    s = %{s | crashes: Map.delete(s.crashes, key)}
    if match?({:pending, _, _}, result), do: schedule({:enqueue, key}, s.o.pending_ms)
    finished(s, key, run.taken)
  end

  defp crashed(s, key, why) do
    run = Map.fetch!(s.running, key)
    item = load(s, key)
    n = Map.get_lazy(s.crashes, key, fn -> stored_crashes(item) end) + 1
    why = String.slice(why, 0, 500)
    Logger.warning("records runner #{s.reader}: #{inspect(key)} crashed (#{n}/#{s.o.max_crashes}): #{why}")

    s =
      if n >= s.o.max_crashes do
        quarantine(s, item, n, why)
        %{s | crashes: Map.delete(s.crashes, key)}
      else
        crash_seen(s, item, n, why)
        schedule({:enqueue, key}, s.o.retry_ms)
        %{s | crashes: Map.put(s.crashes, key, n)}
      end

    finished(s, key, run.taken)
  end

  # Rule 9 across restarts (recs.qnt failStarts survives nodeRestart): the count of crashes in a row is kept in the
  # crash seen record for this wanted version, so a restarted runner continues it instead of starting from 0.
  defp stored_crashes(%{wanted: %Record{version: v}, seen: %Record{state: "error", reason: "crashed (" <> _} = seen}) do
    case seen.data do
      %{@crashes => n, @crashes_v => ^v} when is_integer(n) -> n
      _ -> 0
    end
  end

  defp stored_crashes(%Record{half: "request", version: v, data: %{@crashes => n, @crashes_v => v}}) when is_integer(n),
    do: n

  defp stored_crashes(_item), do: 0

  defp crash_note?(%Record{half: "request", version: v, data: %{@crashes_v => v}}), do: true
  defp crash_note?(_r), do: false

  # the reconciler's own notes in seen.data (a failure count, a step, an expectation) survive the crash writes
  defp crash_data(seen, w, n), do: Map.merge((seen && seen.data) || %{}, %{@crashes => n, @crashes_v => w.version})

  # Rule 2: a crash is written down too, without claiming the wanted version was reached.
  defp crash_seen(s, %{wanted: %Record{} = w, seen: seen}, n, why) do
    sv = (seen && seen.seen_version) || 0
    reason = "crashed (#{n}/#{s.o.max_crashes}): #{why}"
    fields = [seen_version: sv, state: "error", reason: reason, data: crash_data(seen, w, n)]
    write(s, fn -> Store.see(s.store, s.owner, w.kind, w.id, fields) end)
  end

  # a request has no seen half: the count goes into its own data, same state (the next version is the note's)
  defp crash_seen(s, %Record{half: "request"} = r, n, _why) do
    data = %{@crashes => n, @crashes_v => r.version + 1}
    write(s, fn -> Store.advance(s.store, s.owner, r.kind, r.id, r.state, data: data) end)
  end

  defp crash_seen(_s, _item, _n, _why), do: :ok

  defp quarantine(s, %{wanted: %Record{} = w, seen: seen}, n, why) do
    reason = "quarantined after #{n} crashes: #{why}"

    write(s, fn ->
      Store.see(s.store, s.owner, w.kind, w.id,
        seen_version: w.version,
        state: "quarantined",
        reason: reason,
        data: Map.put(crash_data(seen, w, n), "crashes", n)
      )
    end)
  end

  defp quarantine(s, %Record{half: "request"} = r, n, why) do
    reason = "quarantined after #{n} crashes: #{why}"
    write(s, fn -> Store.advance(s.store, s.owner, r.kind, r.id, "failed", reason: reason) end)
  end

  defp quarantine(_s, _item, _n, _why), do: :ok

  defp write(s, fun) do
    case fun.() do
      {:ok, _} -> :ok
      err -> Logger.warning("records runner #{s.reader}: write rejected: #{inspect(err)}")
    end
  end

  # A pass ended: forget the key unless a newer record arrived meanwhile, in which case run it again first.
  defp finished(s, key, taken) do
    s = %{s | running: Map.delete(s.running, key)}

    s =
      case Map.get(s.outstanding, key) do
        ^taken -> %{s | outstanding: Map.delete(s.outstanding, key)}
        nil -> s
        _newer -> enqueue(s, :changed, key)
      end

    save_cursor(s)
  end

  defp clear_crashes(s, key), do: %{s | crashes: Map.delete(s.crashes, key)}

  # The cursor stops just before the oldest record whose pass has not finished.
  defp save_cursor(s) do
    safe = if s.outstanding == %{}, do: s.pulled, else: Enum.min(Map.values(s.outstanding)) - 1

    if safe > s.saved do
      case Store.put_cursor(s.cursor_store, s.reader, s.source, safe) do
        :ok -> %{s | saved: safe}
        _ -> s
      end
    else
      s
    end
  end

  defp parent do
    case Process.get(:"$ancestors") do
      [p | _] when is_pid(p) -> p
      [name | _] when is_atom(name) -> Process.whereis(name)
      _ -> nil
    end
  end

  defp schedule(_msg, :infinity), do: :ok
  defp schedule(msg, ms), do: Process.send_after(self(), msg, ms)
end
