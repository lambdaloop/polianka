# Test-only in-VM command loop for the load harness. Loaded by setup.exs, runs in the same VM as the
# test instance (no distribution needed). Watches RUN/cmd/*.json, runs each command through the same
# hub functions the web uses, writes RUN/results/<name>.json. Never points at the live hub.
#
# commands (all optional fields have defaults):
#   {"op":"spawn","n":10,"tag":"b1"}                 PoliankaWeb.Actions.spawn per child, then waits for each child's first model request
#   {"op":"flood","nid":"s_..","n":50,"tag":"f1"}    n follow_up messages to one session via the hub rpc command
#   {"op":"reads","n":200}                           timed hub reads (Read.table topics/sessions/watches)
#   {"op":"kill","nids":["s_.."]}                    PoliankaWeb.Actions.kill per node
#   {"op":"sleep","ms":1000}                         no-op delay (for ordering)
#
# results: n, accept_ms (hub call returned), first_req_ms (wall time from call to the fake LLM request
# carrying the token), missing (token never seen), errs; percentiles computed in Python (probe_report.py).

defmodule LoadDriver do
  def start(run, tid, edge, root) do
    File.mkdir_p!(Path.join(run, "cmd"))
    File.mkdir_p!(Path.join(run, "results"))
    spawn(fn ->
      Process.put(:lt, {edge, root})
      loop(run, tid)
    end)
  end

  defp loop(run, tid) do
    dir = Path.join(run, "cmd")

    dir
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".json"))
    |> Enum.sort()
    |> Enum.each(fn f ->
      p = Path.join(dir, f)
      # async commands run in a fresh Task: carry the topic context (:lt) into it
      lt = Process.get(:lt)
      go = fn ->
      Process.put(:lt, lt)
      case File.read(p) do
        {:ok, body} ->
          File.rm(p)
          name = String.replace_suffix(f, ".json", "")

          {op, res} =
            case JSON.decode(body) do
              {:ok, cmd} ->
                try do
                  {cmd["op"], run_cmd(cmd, tid, run)}
                rescue
                  e -> {cmd["op"], %{"error" => Exception.message(e)}}
                catch
                  k, v -> {cmd["op"], %{"error" => "#{inspect(k)}: #{inspect(v)}"}}
                end

              _ ->
                {nil, %{"error" => "bad json"}}
            end

          File.write!(Path.join([run, "results", name <> ".json"]), JSON.encode!(Map.put(res, "op", op)))

        _ ->
          :ok
      end
      end
      async? = case File.read(p) do {:ok, b} -> match?({:ok, %{"async" => true}}, JSON.decode(b)); _ -> false end
      if async?, do: Task.start(go), else: go.()
    end)

    Process.sleep(100)
    loop(run, tid)
  end

  defp now, do: System.system_time(:microsecond) / 1_000_000

  defp llm_log(run), do: Path.join(run, "llm.log")

  defp llm_size(run) do
    case File.stat(llm_log(run)) do
      {:ok, %{size: s}} -> s
      _ -> 0
    end
  end

  # first wall-clock time each token appears in a fake-LLM request (from offset `off`)
  defp wait_tokens(run, toks, off, timeout_s) do
    deadline = now() + timeout_s
    do_wait(run, MapSet.new(toks), off, deadline, %{})
  end

  defp do_wait(run, want, off, deadline, found) do
    found = scan(run, off, want, found)
    missing = MapSet.difference(want, MapSet.new(Map.keys(found)))

    cond do
      MapSet.size(missing) == 0 -> found
      now() > deadline -> found
      true ->
        Process.sleep(20)
        do_wait(run, want, off, deadline, found)
    end
  end

  defp scan(run, off, want, found) do
    case File.open(llm_log(run), [:read, :binary]) do
      {:ok, io} ->
        {:ok, _} = :file.position(io, off)
        data = IO.binread(io, :eof)
        File.close(io)

        data
        |> then(fn d -> if is_binary(d), do: String.split(d, "\n", trim: true), else: [] end)
        |> Enum.reduce(found, fn line, acc ->
          case JSON.decode(line) do
            {:ok, rec} ->
              lu = rec["last_user"] || ""
              t = rec["t"]

              Enum.reduce(want, acc, fn tok, a ->
                if not Map.has_key?(a, tok) and String.contains?(lu, tok), do: Map.put(a, tok, t), else: a
              end)

            _ ->
              acc
          end
        end)

      _ ->
        found
    end
  end

  # same edge command path as Polianka.Topic.create (lib/polianka/topic/create.ex:43-57), role worker
  defp spawn_child(tid, edge, root, name, task) do
    sid = "s_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    spawned = %{
      "type" => "session.spawned",
      "node" => sid,
      "payload" => %{"session" => %{"id" => sid, "name" => name, "parent" => root, "depth" => 1, "kind" => "jcode", "status" => "starting", "role" => "worker"}}
    }

    cmd = %{
      "op" => "spawn",
      "session" => sid,
      "topic" => tid,
      "role" => "worker",
      "name" => name,
      "parent" => root,
      "model" => nil,
      "spawn" => %{"task" => task, "context" => "fresh"}
    }

    with {:ok, _} <- Polianka.Topic.append(tid, [spawned]),
         {:ok, _} <- Polianka.EdgeLink.Core.command(edge, "spawn:" <> sid, cmd, 60_000) do
      {:ok, sid}
    else
      other -> {:error, other}
    end
  end

  defp run_cmd(%{"op" => "spawn"} = c, tid, run) do
    n = c["n"] || 1
    tag = c["tag"] || "sp"
    off = llm_size(run)
    t_start = now()

    calls =
      for i <- 1..n do
        tok = "#{tag}c#{i}x#{System.unique_integer([:positive])}"
        t0 = now()
        {edge, root} = Process.get(:lt)
        r = spawn_child(tid, edge, root, "#{tag}-#{i}", "text 2 5 #{tok}")
        t1 = now()
        %{tok: tok, t0: t0, accept_ms: (t1 - t0) * 1000, ok: match?({:ok, _}, r), sid: (case r do {:ok, s} -> s; _ -> nil end), err: if(match?({:ok, _}, r), do: nil, else: inspect(r) |> String.slice(0, 160))}
      end

    seen = wait_tokens(run, Enum.map(calls, & &1.tok), off, c["timeout_s"] || 180)

    rows =
      Enum.map(calls, fn x ->
        case Map.get(seen, x.tok) do
          nil -> %{accept_ms: x.accept_ms, ok: x.ok, err: x.err, sid: x.sid, first_req_ms: nil}
          t -> %{accept_ms: x.accept_ms, ok: x.ok, err: x.err, sid: x.sid, first_req_ms: (t - x.t0) * 1000}
        end
      end)

    %{"n" => n, "tag" => tag, "wall_s" => now() - t_start, "rows" => rows}
  end

  defp run_cmd(%{"op" => "flood"} = c, tid, run) do
    n = c["n"] || 10
    tag = c["tag"] || "fl"
    nid = c["nid"]
    off = llm_size(run)

    calls =
      for i <- 1..n do
        tok = "#{tag}m#{i}x#{System.unique_integer([:positive])}"
        args = %{"rpc" => %{"type" => "follow_up", "message" => "text 1 5 #{tok}"}}
        cmd = %{"op" => "rpc", "args" => args, "node" => nid, "actor" => "human", "via" => "web", "idem_key" => nil}
        t0 = now()
        r = Polianka.Topic.command(tid, cmd, 15_000)
        t1 = now()
        %{tok: tok, t0: t0, accept_ms: (t1 - t0) * 1000, ok: match?({:ok, _}, r) or match?(%{}, r), err: if(match?({:error, _}, r), do: inspect(r) |> String.slice(0, 160), else: nil)}
      end

    seen = wait_tokens(run, Enum.map(calls, & &1.tok), off, c["timeout_s"] || 240)

    rows =
      Enum.map(calls, fn x ->
        case Map.get(seen, x.tok) do
          nil -> %{accept_ms: x.accept_ms, ok: x.ok, err: x.err, first_req_ms: nil}
          t -> %{accept_ms: x.accept_ms, ok: x.ok, err: x.err, first_req_ms: (t - x.t0) * 1000}
        end
      end)

    %{"n" => n, "tag" => tag, "nid" => nid, "rows" => rows}
  end

  defp run_cmd(%{"op" => "reads"} = c, tid, _run) do
    n = c["n"] || 100

    lat =
      for _ <- 1..n, table <- ["topics", "sessions", "watches"] do
        t0 = now()
        r = PoliankaWeb.Read.table(tid, table, [])
        {table, (now() - t0) * 1000, match?({:ok, _}, r)}
      end

    %{"n" => n, "rows" => Enum.map(lat, fn {t, ms, ok} -> %{table: t, ms: ms, ok: ok} end)}
  end

  defp run_cmd(%{"op" => "kill"} = c, _tid, _run) do
    rows =
      for nid <- c["nids"] || [] do
        t0 = now()
        r = PoliankaWeb.Actions.kill(nid, [])
        %{nid: nid, ms: (now() - t0) * 1000, ok: match?({:ok, _}, r), err: if(match?({:ok, _}, r), do: nil, else: inspect(r) |> String.slice(0, 160))}
      end

    %{"rows" => rows}
  end

  defp run_cmd(%{"op" => "sleep"} = c, _tid, _run) do
    Process.sleep(c["ms"] || 1000)
    %{"slept" => c["ms"] || 1000}
  end

  defp run_cmd(%{"op" => "procs"}, _tid, _run) do
    info = fn name ->
      case Process.whereis(name) do
        nil -> nil
        pid ->
          {:message_queue_len, q} = Process.info(pid, :message_queue_len)
          {:current_function, cf} = Process.info(pid, :current_function)
          {:reductions, red} = Process.info(pid, :reductions)
          {:total_heap_size, heap} = Process.info(pid, :total_heap_size)
          %{"queue" => q, "fun" => inspect(cf), "reductions" => red, "heap_words" => heap}
      end
    end

    %{
      "runtime" => info.(Polianka.Edge.Runtime),
      "tasks_sup" => info.(Polianka.Tasks),
      "logger" => info.(Logger),
      "children" => (try do DynamicSupervisor.count_children(Polianka.Tasks) catch _, _ -> nil end) |> then(&(if &1, do: Map.new(&1), else: nil)),
      "procs" => length(Process.list())
    }
  end

  # sample the runtime's stack every gap_ms for secs seconds: histogram of the top application frame
  # while it is busy, and the longest contiguous busy run (where a tick or a call blocks)
  defp run_cmd(%{"op" => "sample"} = c, _tid, _run) do
    secs = c["secs"] || 60
    gap = c["gap_ms"] || 10
    pid = Process.whereis(Polianka.Edge.Runtime)
    old_depth = :erlang.system_flag(:backtrace_depth, 40)
    frame = fn {m, f, a, loc} -> "#{inspect(m)}.#{f}/#{if is_list(a), do: length(a), else: a}:#{loc[:line] || "?"}" end
    top = fn stack ->
      apps = Enum.filter(stack, fn {m, _, _, _} -> String.starts_with?(inspect(m), "Polianka") end)
      case apps do
        [h | _] -> frame.(h)
        [] -> case stack do [h | _] -> frame.(h); [] -> "none" end
      end
    end
    deadline = System.monotonic_time(:millisecond) + secs * 1000
    loop = fn loop, acc ->
      if System.monotonic_time(:millisecond) >= deadline do
        acc
      else
        info = Process.info(pid, [:current_function, :current_stacktrace]) || []
        cf = info[:current_function]
        idle = match?({:gen_server, :loop, _}, cf) or match?({:erts_internal, _, _}, cf) or match?({:prim_inet, _, _}, cf)
        now = System.monotonic_time(:millisecond)
        key = if idle, do: :idle, else: top.(info[:current_stacktrace] || [])
        acc = Map.update(acc, :n, 1, &(&1 + 1))
        acc = if idle, do: Map.update(acc, :idle, 1, &(&1 + 1)), else: Map.update(acc, :busy, 1, &(&1 + 1))
        acc = if idle, do: acc, else: Map.update(acc, :hist, %{key => 1}, &Map.update(&1, key, 1, fn v -> v + 1 end))
        # run tracking: the same busy key in consecutive samples
        acc =
          case acc[:run] do
            {^key, t0, _, w0} when not idle -> Map.put(acc, :run, {key, t0, now, w0})
            _ ->
              acc = if acc[:run], do: close_run(acc, acc[:run]), else: acc
              if idle, do: Map.put(acc, :run, nil), else: Map.put(acc, :run, {key, now, now, System.os_time(:millisecond)})
          end
        Process.sleep(gap)
        loop.(loop, acc)
      end
    end
    res = loop.(loop, %{})
    res = if res[:run], do: close_run(res, res[:run]), else: res
    :erlang.system_flag(:backtrace_depth, old_depth)
    hist = (res[:hist] || %{}) |> Enum.sort_by(fn {_, v} -> -v end) |> Enum.take(25) |> Enum.map(fn {k, v} -> %{"frame" => k, "samples" => v} end)
    runs = (res[:runs] || []) |> Enum.sort_by(fn r -> -r["ms"] end) |> Enum.take(40)
    %{"n" => res[:n] || 0, "idle" => res[:idle] || 0, "busy" => res[:busy] || 0, "hist" => hist, "longest_busy_runs" => runs}
  end

  defp close_run(acc, {key, t0, t1, w0}) do
    ms = t1 - t0
    if ms >= 20 do
      r = %{"frame" => key, "ms" => ms, "wall_start_ms" => w0}
      Map.update(acc, :runs, [r], &[r | &1])
    else
      acc
    end
    |> Map.put(:run, nil)
  end

  defp run_cmd(%{"op" => "rtping"} = c, tid, _run) do
    n = c["n"] || 200
    gap = c["gap_ms"] || 100

    lat =
      for _ <- 1..n do
        t0 = now()
        r = try do Polianka.Edge.Runtime.runtime(tid) catch k, e -> {:error, {k, e}} end
        ms = (now() - t0) * 1000
        Process.sleep(gap)
        {ms, not match?({:error, _}, r)}
      end

    ms = lat |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    pct = fn p -> Enum.at(ms, min(length(ms) - 1, round(p * (length(ms) - 1)))) end

    %{"n" => n, "gap_ms" => gap, "errors" => Enum.count(lat, fn {_, ok} -> not ok end),
      "p50" => pct.(0.5), "p95" => pct.(0.95), "p99" => pct.(0.99), "max" => List.last(ms),
      "over_1s" => Enum.count(ms, &(&1 > 1000)), "over_250ms" => Enum.count(ms, &(&1 > 250))}
  end

  # Arms n command watches (every `every` s, min 15) through the topic's watch hub. register/3 runs the
  # first check before it returns, so register_ms is arm-to-first-check. checks_* counts the checks each watch
  # ran after waiting 2.5 intervals (3 expected: first check plus 2 scheduled ones).
  defp run_cmd(%{"op" => "watch"} = c, tid, _run) do
    {_edge, root} = Process.get(:lt)
    n = c["n"] || 5
    every = c["every"] || 15
    tag = c["tag"] || "w"
    hub = Polianka.Edge.Runtime.Hosts.watches(tid)

    regs =
      for i <- 1..n do
        name = "lt-#{tag}-#{i}"
        spec = %{"name" => name, "title" => name, "intent" => "load test", "check" => "echo ok",
                 "done_when" => %{"regex" => "^DONE$"}, "wake" => "load test, no action", "every" => every}
        t0 = now()
        r = try do Polianka.Watches.register(hub, spec, %{owner: root, node: root, tool_call: nil}) catch k, e -> {:error, {k, e}} end
        {name, (now() - t0) * 1000, is_tuple(r) and elem(r, 0) == :ok}
      end

    Process.sleep(round(every * 2.5 * 1000))
    mine = try do Polianka.Watches.list(hub) catch _, _ -> [] end
    mine = Enum.filter(mine, &String.starts_with?(&1["name"] || "", "lt-#{tag}-"))
    counts = Enum.map(mine, &get_in(&1, ["checks", "count"]))
    ms = regs |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    pct = fn p -> Enum.at(ms, min(length(ms) - 1, round(p * (length(ms) - 1)))) end

    for {name, _, _} <- regs, do: (try do Polianka.Watches.unregister(hub, name, "load test done") catch _, _ -> :ok end)

    %{"n" => n, "every" => every, "registered" => Enum.count(regs, &elem(&1, 2)),
      "register_p50" => pct.(0.5), "register_p95" => pct.(0.95), "register_max" => List.last(ms),
      "watches_seen" => length(mine), "checks_frequencies" => Enum.frequencies(counts)}
  end

  defp run_cmd(c, _tid, _run), do: %{"error" => "unknown op #{inspect(c["op"])}"}
end
