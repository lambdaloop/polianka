defmodule Polianka.Adopt do
  @moduledoc """
  Moves a TS-hosted topic's jcode sessions to the Elixir edge runtime and back,
  between turns (hosts-plan, lane hosts-B).

  The runtime flag is per topic (`Polianka.Edge.Runtime` op `set_runtime`, a
  `topic.settings_changed` event with `patch.runtime`): the TS root owns every
  child of its topic, so switching stops the root and adopts its jcode children.

  Safety (TS rules, locks.ts / children.ts): Elixir takes the topic's
  `root.lock` before stopping the root and heartbeats it (`Polianka.Adopt.Lock`
  via the runtime), so neither a relaunched root nor a shadow promotes; the
  root is signalled only after its host, argv and start time check out; the
  switch phase is persisted (`elixir-adopt.json`, 0600) and any failure after
  the root stopped, or a crash found by the next call, rolls back to TS.

  `to_elixir/3`:
    1. waits until no selected child is `working` in the TS registry,
    2. records the root's argv, cwd and env (`<root home>/elixir-adopt.json`) for
       the hand-back, then SIGTERMs the root from `root.lock`. The TS root closes
       its children's sockets, each host runs `closeJcodeClient` (no cancel), and
       the jcode daemon exits with its host,
    3. waits for the root and each child's daemon (`active_pids`) to be gone,
    4. writes `polianka-session.json` `{jsid}` in each child's JCODE_HOME and has
       the runtime `adopt` it: Session.Server attaches the same jcode session id
       with the same home, cwd (worktree), access, model and thinking.

  `to_ts/3` releases the adopted sessions (daemons reaped), sets the flag back to
  `ts`, marks the registry rows paused (`status_reason` `settled`, so the root
  starts each host on its next message, children.ts) and relaunches the root with
  the recorded command (or `opts[:ts_launch]`), then waits for a live root.lock.

  Every wait has a deadline (`:timeout_ms`, default 60 s).
  """
  require Logger
  alias Polianka.Adopt.{Lock, TsTopic}
  alias Polianka.Pi.Switch
  alias Polianka.Edge.Runtime

  @timeout 60_000
  # the adopt itself gets a fresh window once the root is stopped: waiting for idle
  # must not eat it (the 00:44Z jcode switch spent most of its 60 s waiting for idle)
  @switch_timeout 120_000
  @term_ms 20_000
  @cmd_ms 5_000
  @adopt_file "elixir-adopt.json"

  @doc "Read-only: the topic's sessions with home, jsid, model, thinking, access and worktree."
  def list(folder, slug, opts \\ []), do: TsTopic.read(folder, slug, opts)

  @doc "The persisted switch record (`phase`: stopping | adopting | adopted | releasing), or nil."
  def phase(folder, slug, opts \\ []) do
    with {:ok, t} <- list(folder, slug, opts), {:ok, rec} <- TsTopic.read_json(adopt_file(t)), do: rec, else: (_ -> nil)
  end

  @doc """
  Switch the topic to Elixir. Options: `:runtime` (server, default Runtime),
  `:only` (session ids, default every jcode child with a session file that is not
  complete/stopped), `:topic` (core topic id, default `entry.topic_id`),
  `:run_root` (short dir for per-session daemon run dirs), `:timeout_ms`,
  `:term_ms` (SIGTERM grace before SIGKILL), `:root_match` (fun argv -> bool,
  default: a `polianka-jcode.mjs` argv naming the slug), `:ts_launch`.
  A crashed earlier switch (phase file not `adopted`) is rolled back first.
  Any failure after the root is stopped rolls back to TS.
  Returns `{:ok, [%{id, jsid, home}]}`.
  """
  def to_elixir(folder, slug, opts \\ []) do
    dl = deadline(opts)
    rt = opts[:runtime] || Runtime
    with :ok <- recover(folder, slug, opts),
         :ok <- pi_switch_in(folder, slug, opts),
         {:ok, t} <- list(folder, slug, opts),
         picks = pick(t, opts),
         :ok <- if(picks == [] and pi_pick(t, opts) == [] and manager(t, opts) == nil, do: {:error, :no_adoptable_sessions}, else: :ok),
         ids = Enum.map(picks ++ pi_pick(t, opts), & &1.id),
         {:ok, t} <- wait_idle(folder, slug, opts, watch_ids(t, ids), dl),
         picks = pick(t, opts),
         pis = pi_pick(t, opts),
         mgr = manager(t, opts),
         {:ok, root} <- verify_root(t, opts) do
      topic = opts[:topic] || t.entry["topic_id"]
      gen = Lock.new_gen()
      lock = TsTopic.lock_path(t.folder, t.entry["topic_id"])
      rec = %{"phase" => "stopping", "topic" => topic, "gen" => gen, "lock" => lock, "root" => root,
              "sessions" => Enum.map(picks, &%{"id" => &1.id, "jsid" => &1.jsid, "home" => &1.home}) ++
                Enum.map(pis, &%{"id" => &1.id, "from" => "pi", "home" => Polianka.Pi.Child.home(t.home, &1.id)}), "at" => System.os_time(:millisecond)}
      # "run": the manager daemon's run dir, so `pjcode <slug>` (and /topic) attach a TUI to it
      rec = if mgr, do: Map.put(rec, "manager", %{"id" => mgr.id, "jsid" => mgr.jsid, "home" => mgr.home, "run" => run_dir(opts, mgr.home)}), else: rec
      undo = fn why -> undo_prestop(t, rt, topic, lock, gen); {:error, why} end
      with :ok <- save(t, rec),
           :ok <- setrt(rt, topic, "adopting", false),
           :ok <- Lock.take(lock, gen, t.lock) |> ok_or(:lock) do
        # our lock is in place before the signal: the root's release() then
        # leaves it (pid/gen mismatch), so no shadow sees a free lock
        case stop_root(root, opts, t) do
          :ok -> after_stop(t, rt, rec, picks, pis, mgr, opts, switch_deadline(opts, dl))
          {:error, why} -> undo.({:stop_root_failed, why})
        end
      else
        {:error, why} -> undo.(why)
      end
    end
  end

  defp after_stop(t, rt, rec, picks, pis, mgr, opts, dl) do
    %{"topic" => topic, "gen" => gen, "lock" => lock} = rec
    ids = Enum.map(picks ++ pis, & &1.id)
    res =
      with :ok <- wait_gone(Enum.map(picks ++ List.wrap(mgr), & &1.daemon_pid), dl) |> ok_or(:daemons),
           # the dying root's heartbeat may have rewritten the lock with its own
           # info: take it back from exactly that holder, anyone else won a race
           :ok <- Lock.take(lock, gen, t.lock) |> ok_or(:lock_lost),
           :ok <- accepted(Runtime.handle(rt, %{"op" => "hold_lock", "topic" => topic, "path" => lock, "gen" => gen})),
           {:ok, t2} <- list(t.folder, t.slug, opts),
           :ok <- (case busy_unless_forced(t2, watch_ids(t2, ids), opts) do m when m == %{} -> :ok; m -> {:error, {:busy_after_stop, m}} end),
           :ok <- save(t, %{rec | "phase" => "adopting"}),
           # pi children become jcode children now (the root, the registry's other writer, is down): seeded, not started
           :ok <- convert_pi(t2, Enum.filter(pis, &(&1.id in Enum.map(t2.sessions, fn s -> s.id end)))),
           {:ok, t2} <- list(t.folder, t.slug, opts),
           all = pick(t2, Keyword.put(opts, :only, ids)) ++ List.wrap(mgr),
           :ok <- adopt_all(t2, rt, topic, ids, mgr, opts),
           {:ok, res} <- wait_live(rt, Enum.map(all, & &1.id), dl, Enum.map(all, &%{id: &1.id, jsid: &1.jsid, home: &1.home, role: &1.role || "worker"})),
           _ = if(mgr, do: Switch.take_pending_model(mgr.home)),
           :ok <- setrt(rt, topic, "elixir", false),
           :ok <- save(t, %{rec | "phase" => "adopted"}),
           :ok <- if(mgr, do: announce(t, topic, mgr, opts), else: :ok) do
        {:ok, res}
      end
    case res do
      {:ok, _} -> res
      {:error, why} ->
        Logger.warning("adopt #{t.slug}: #{inspect(why)} after the root stopped, rolling back to TS")
        {:error, {:rolled_back, why, rollback(t, rt, rec, opts)}}
    end
  end

  defp adopt_all(t, rt, topic, ids, mgr, opts) do
    Enum.reduce_while(pick(t, Keyword.put(opts, :only, ids)) ++ List.wrap(mgr), :ok, fn s, :ok ->
      write_jsid(s.home, s.jsid)
      cmd = %{"op" => "adopt", "session" => s.id, "topic" => topic, "role" => s.role || "worker", "name" => s.name,
              "parent" => s.parent, "home" => s.home, "run" => run_dir(opts, s.home), "cwd" => s.cwd, "jsid" => s.jsid,
              "access" => s.access, "model" => s.model, "thinking" => s.thinking}
      # the manager carries the topic slug (its action logs go to dev/topics/<slug>)
      cmd = if mgr && s.id == mgr.id, do: Map.put(cmd, "slug", t.slug), else: cmd
      case accepted(Runtime.handle(rt, reject_nil(cmd))) do
        :ok -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, {:adopt_refused, s.id, e}}}
      end
    end)
  end

  @doc """
  Hand the topic back to the TS root: wait until every adopted session is
  between turns, release them (daemons gone), flag `ts`, mark the rows paused
  (`settled`), drop our root.lock and relaunch the recorded root (or
  `opts[:ts_launch]`, fun `folder, slug -> {:ok, os_pid}`), then wait for that
  pid to hold a fresh root.lock.
  """
  def to_ts(folder, slug, opts \\ []) do
    dl = deadline(opts)
    rt = opts[:runtime] || Runtime
    with {:ok, t} <- list(folder, slug, opts),
         {:ok, rec} <- TsTopic.read_json(adopt_file(t)) |> ok_or(:not_adopted) do
      topic = rec["topic"]
      ours = adopted(rt, topic, opts)
      with :ok <- wait_rt_idle(opts, Enum.map(ours, & &1["id"]), dl),
           :ok <- save(t, Map.put(rec, "phase", "releasing")) do
        rollback(t, rt, rec, opts)
      end
    end
  end

  @doc "Roll back a switch that crashed half way (phase stopping / adopting / releasing): back to TS. No-op otherwise."
  def recover(folder, slug, opts \\ []) do
    with {:ok, t} <- list(folder, slug, opts),
         {:ok, rec} <- TsTopic.read_json(adopt_file(t)) do
      case rec["phase"] do
        "adopted" -> {:error, :already_adopted}
        _ ->
          Logger.warning("adopt #{slug}: phase #{rec["phase"]} left by an earlier run, rolling back to TS")
          case rollback(t, opts[:runtime] || Runtime, rec, opts) do
            {:ok, _} -> :ok
            e -> {:error, {:recover_failed, e}}
          end
      end
    else
      {:error, {:unreadable, _}} -> :ok
      e -> e
    end
  end

  # back to TS from any point after our lock was taken: release what we run,
  # wait for those daemons, flag ts, rows paused, drop the lock, relaunch the
  # root unless another live TS root already holds the lock
  defp rollback(t, rt, rec, opts) do
    dl = deadline(opts)
    topic = rec["topic"]
    ours = adopted(rt, topic, Keyword.delete(opts, :only))
    # sessions spawned while the topic ran on Elixir have no TS host to go back to:
    # stop them with a reason (they share the manager's daemon, which is released next)
    for s <- native_children(rt, topic),
        do: Runtime.handle(rt, %{"op" => "kill", "session" => s["id"], "reason" => "topic moved back to TS"})
    released = for s <- ours, do: {s, Runtime.handle(rt, %{"op" => "release", "session" => s["id"]})}
    bad = for {s, r} <- released, r["accepted"] != true, do: {s["id"], r["error"]}
    runs = for {_, r} <- released, r["accepted"] == true, do: r["run"]
    # the manager is the root's own session: the relaunched root resumes it, its row is not a paused child
    mgr_id = get_in(rec, ["manager", "id"])
    ids = Enum.uniq(Enum.map(rec["sessions"] || [], & &1["id"]) ++ Enum.map(ours, & &1["id"])) -- [mgr_id]
    rows = for id <- ids, Enum.any?(t.rows, &(&1["id"] == id)), into: %{},
             do: {id, %{"status" => "paused", "status_reason" => "settled", "outer_pid" => nil}}
    with [] <- bad,
         :ok <- wait_daemons_gone(runs, opts, dl),
         :ok <- setrt(rt, topic, "ts", true),
         :ok <- TsTopic.update_rows(t.folder, t.entry, rows),
         :ok <- accepted(Runtime.handle(rt, %{"op" => "drop_lock", "topic" => topic})),
         :ok <- Lock.release(rec["lock"], rec["gen"]),
         # out of the transient phases before any root starts: a waiting terminal (root-aside.json) starts on "released"
         :ok <- save(t, Map.put(rec, "phase", "released")),
         {:ok, pid} <- relaunch_unless_held(t, rec, opts, dl) do
      File.rm(adopt_file(t))
      {:ok, pid}
    else
      bad when is_list(bad) -> {:error, {:release_failed, bad}}
      e -> e
    end
  end

  # G59/G60: the root home's topic.json before the switch. A topic started in pi (no topic.json, pi's root session
  # file names it) is adopted with pi's conversation, cost and model; a topic pi went on with since the last
  # switch gets pi's new turns. A live pi root refuses the switch.
  defp pi_switch_in(folder, slug, opts) do
    folder = TsTopic.realpath(folder)
    # J56: a slug the TS root accepts; a folder without .pi/hub.json inherits the paired hub
    if TsTopic.valid_slug?(slug), do: pi_switch_in2(folder, slug, opts), else: {:error, {:bad_slug, slug}}
  end

  defp pi_switch_in2(folder, slug, opts) do
    case TsTopic.ensure_hub_json(folder, opts[:env] || System.get_env()) do
      {:created, p} -> Logger.info("adopt: created #{p}")
      _ -> :ok
    end
    home = opts[:root_home] || TsTopic.root_home(folder, slug, opts[:state_dir] || TsTopic.state_dir())
    case Switch.prepare_jcode_root(home, folder, slug, Keyword.take(opts, [:find])) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  defp relaunch_unless_held(t, rec, opts, dl) do
    case Lock.read(rec["lock"]) do
      %{"pid" => p} = l when is_integer(p) ->
        if Lock.stale?(l), do: launch_root(t, rec, opts, dl), else: {:ok, {:held_by, p}}
      _ -> launch_root(t, rec, opts, dl)
    end
  end

  defp undo_prestop(t, rt, topic, lock, gen) do
    Lock.release(lock, gen)
    setrt(rt, topic, "ts", true)
    File.rm(adopt_file(t))
  end

  # ------------------------------------------------------------ steps

  defp pick(t, opts) do
    Enum.filter(t.sessions, fn s ->
      s.harness == "jcode" and is_binary(s.jsid) and is_binary(s.cwd) and s.status not in ~w(complete stopped) and
        s.id != t.root_session and
        (opts[:only] == nil or s.id in opts[:only])
    end)
  end

  # pi children (harness pi, not complete/stopped): converted to jcode children at switch time (Polianka.Pi.Child)
  defp pi_pick(t, opts) do
    Enum.filter(t.sessions, fn s ->
      s.harness == "pi" and is_binary(s.cwd) and s.status not in ~w(complete stopped) and s.id != t.root_session and
        (opts[:only] == nil or s.id in opts[:only])
    end)
  end

  defp convert_pi(_t, []), do: :ok
  defp convert_pi(t, pis) do
    TsTopic.update_rows(t.folder, t.entry, Map.new(pis, &{&1.id, Polianka.Pi.Child.convert(t.home, &1)}))
  end

  # The root's own jcode session as the topic's manager (jcode-root.ts): home = the
  # root home, jsid = topic.json "sid", cwd = the topic folder. Model and thinking:
  # topic.json `pending_model` (pi's, not yet taken up) or the root row's; neither:
  # nil, the attached jcode session keeps its saved model. `manager: false` skips it.
  defp manager(t, opts) do
    if opts[:manager] != false and is_binary(t.root_jsid) and is_binary(t.root_session) and
         (opts[:only] == nil or t.root_session in opts[:only]) do
      row = Enum.find(t.rows, &(&1["id"] == t.root_session)) || %{}
      pm = case TsTopic.topic_json(t.home) do {:ok, %{"pending_model" => %{} = pm}} -> pm; _ -> %{} end
      model = if is_binary(pm["id"]), do: Enum.join(Enum.filter([pm["provider"], pm["id"]], &is_binary/1), "/"), else: row["model"]
      %{id: t.root_session, jsid: t.root_jsid, home: t.home, cwd: t.folder, role: "manager", name: row["name"] || "manager",
        parent: nil, access: row["access"], model: model, thinking: pm["thinking"] || row["thinking"],
        daemon_pid: TsTopic.daemon_pid(t.home, t.root_jsid)}
    end
  end

  # topic.hello on the topic's event stream (Topic.Create's shape): Topic.Server marks
  # the topic native and routes hub commands to this edge; the relaunched TS root's own
  # hello clears it. Sent through `opts[:publish]` (fun sid, topic, ev) or EdgeLink.Client.
  defp announce(t, topic, mgr, opts) do
    edge = opts[:edge] || Polianka.Jcode.Daemon.edge_id()
    ev = %{"type" => "topic.hello", "node" => mgr.id,
           "payload" => %{"host" => edge, "edge" => edge, "native" => true, "root_mode" => "native", "adopted" => true,
                          "capabilities" => Polianka.Edge.Runtime.capabilities(),
                          "topic" => %{"id" => topic, "name" => t.entry["name"], "title" => t.entry["title"] || t.entry["name"], "root_session" => mgr.id}}}
    case opts[:publish] do
      f when is_function(f, 3) -> f.(mgr.id, topic, ev)
      _ ->
        link = opts[:link] || Polianka.EdgeLink.Client
        if is_pid(link) or Process.whereis(link), do: Polianka.EdgeLink.Client.publish(link, mgr.id, topic, ev),
          else: Logger.warning("adopt #{t.slug}: no edge link, topic.hello (native) not sent")
    end
    :ok
  end

  # the picked children plus the root session: the root's own turn must be over too
  defp watch_ids(t, ids), do: Enum.uniq(ids ++ List.wrap(t.root_session)) |> Enum.filter(fn id -> Enum.any?(t.rows, &(&1["id"] == id)) end)

  defp wait_idle(folder, slug, opts, ids, dl) do
    with {:ok, t} <- list(folder, slug, opts) do
      busy = busy_unless_forced(t, ids, opts)
      cond do
        busy == %{} -> {:ok, t}
        past?(dl) -> {:error, {:busy, busy}}
        true -> Process.sleep(250); wait_idle(folder, slug, opts, ids, dl)
      end
    end
  end

  # force: true (Lili: "restart them anyway") switches between turns as far as it can see,
  # but does not wait on leftovers (old answers, kernels, stale cards): they are logged.
  defp busy_unless_forced(t, ids, opts) do
    busy = TsTopic.busy(t, ids)
    if opts[:force] && busy != %{} do
      Logger.warning("adopt #{t.slug}: forced past #{inspect(busy, limit: 20)}")
      %{}
    else
      busy
    end
  end

  defp wait_rt_idle(opts, ids, dl) do
    m = opts[:session] || Polianka.Session.Server
    busy =
      for id <- ids, i = safe(fn -> m.info(id) end),
          not (is_map(i) and i[:status] in [:idle, :errored] and (i[:follow_ups] || 0) == 0 and (i[:background] || []) == []),
          do: {id, i && i[:status]}
    cond do
      busy == [] -> :ok
      past?(dl) -> {:error, {:busy, busy}}
      true -> Process.sleep(250); wait_rt_idle(opts, ids, dl)
    end
  end

  defp native_children(rt, topic) do
    Runtime.sessions(rt) |> Map.values()
    |> Enum.filter(&(&1["topic"] == topic and &1["adopted"] != true and &1["status"] in ~w(starting live)))
  end

  defp adopted(rt, topic, opts) do
    ours = Runtime.sessions(rt) |> Map.values() |> Enum.filter(&(&1["topic"] == topic and &1["adopted"] == true and &1["status"] in ~w(starting live)))
    if opts[:only], do: Enum.filter(ours, &(&1["id"] in opts[:only])), else: ours
  end

  # The root from root.lock, checked before we signal anything: the lock's
  # host is this host, its pid runs a polianka-jcode root for this slug, and we
  # keep its start time so a reused pid is never signalled. No live root: nil.
  defp verify_root(%{lock: nil}, _), do: {:ok, nil}
  defp verify_root(t, opts) do
    l = t.lock
    p = l["pid"]
    cond do
      not is_integer(p) -> {:ok, nil}
      l["host"] != TsTopic.hostname() -> {:error, {:root_on_other_host, l["host"]}}
      TsTopic.live_pid(p) == nil -> {:ok, nil}
      true ->
        argv = TsTopic.cmdline(p)
        match = opts[:root_match] || fn a -> Enum.any?(a, &(Path.basename(&1) in ["pjcode", "polianka-jcode", "polianka-jcode.mjs"])) and t.slug in a end
        with true <- match.(argv) || {:error, {:not_a_root, p, argv}},
             {:ok, st} <- TsTopic.start_time(p) |> ok_or(:no_start_time),
             {:ok, cwd} <- File.read_link("/proc/#{p}/cwd"),
             {:ok, env} <- File.read("/proc/#{p}/environ") do
          {:ok, %{"pid" => p, "start" => st, "argv" => argv, "cwd" => cwd, "lock_gen" => l["gen"],
                  "env" => Map.new(split0(env), &(List.to_tuple(String.split(&1, "=", parts: 2)) |> pad()))}}
        else
          {:error, _} = e -> e
          e -> {:error, {:root_unreadable, e}}
        end
    end
  end

  # SIGTERM the exact process (pid + start time re-checked right before), wait
  # `term_ms`, then SIGKILL the same process; every kill's exit status checked
  defp stop_root(nil, _, _), do: :ok
  defp stop_root(root, opts, t) do
    # an interactive root that can step aside (polianka-jcode writes root-aside.json): SIGUSR2 tears it
    # down and re-execs it in place, so Lili's terminal stays and attaches to our daemon afterwards
    rpid = root["pid"]

    case aside(t) do
      %{"pid" => ^rpid, "mode" => "root"} ->
        pid = rpid
        with :ok <- signal(root, "USR2") do
          case wait_aside(t, root, deadline(timeout_ms: max(opts[:term_ms] || @term_ms, 15_000))) do
            :ok -> :ok
            :timeout ->
              Logger.warning("adopt #{t.slug}: root #{pid} did not step aside, stopping it")
              stop_root(root, opts)
          end
        end
      _ -> stop_root(root, opts)
    end
  end

  @doc false
  # the step-aside marker of an interactive root, when its process is alive
  def aside(t) do
    case TsTopic.read_json(Path.join(t.home, "root-aside.json")) do
      {:ok, %{"pid" => pid} = m} when is_integer(pid) -> if TsTopic.live_pid(pid), do: m
      _ -> nil
    end
  end

  defp wait_aside(t, root, dl) do
    cond do
      not same?(root) -> :ok
      match?(%{"mode" => m} when m in ["aside", "attached"], aside(t)) -> :ok
      past?(dl) -> :timeout
      true -> Process.sleep(100); wait_aside(t, root, dl)
    end
  end

  defp stop_root(root, opts) do
    with :ok <- signal(root, "TERM") do
      case wait_exit(root, deadline(timeout_ms: opts[:term_ms] || @term_ms)) do
        :ok -> :ok
        :timeout ->
          with :ok <- signal(root, "KILL"), do: (if wait_exit(root, deadline(timeout_ms: 5_000)) == :ok, do: :ok, else: {:error, :root_survived_kill})
      end
    end
  end

  defp same?(root), do: TsTopic.start_time(root["pid"]) == {:ok, root["start"]}

  defp signal(root, sig) do
    if same?(root) do
      case cmd("kill", ["-#{sig}", Integer.to_string(root["pid"])]) do
        {:ok, {_, 0}} -> :ok
        {:ok, {out, c}} -> if same?(root), do: {:error, {:kill_failed, sig, c, out}}, else: :ok
        e -> e
      end
    else
      :ok
    end
  end

  defp wait_exit(root, dl) do
    cond do
      not same?(root) -> :ok
      past?(dl) -> :timeout
      true -> Process.sleep(100); wait_exit(root, dl)
    end
  end

  defp wait_gone(pids, dl) do
    live = Enum.filter(pids, &TsTopic.live_pid/1)
    cond do
      live == [] -> :ok
      past?(dl) -> {:error, {:still_running, live}}
      true -> Process.sleep(100); wait_gone(live, dl)
    end
  end

  defp wait_daemons_gone(runs, opts, dl) do
    alive = opts[:daemon_alive] || (&Polianka.Jcode.Daemon.bridge_running?/1)
    live = Enum.filter(runs, &(is_binary(&1) and alive.(&1)))
    cond do
      live == [] -> :ok
      past?(dl) -> {:error, {:daemons_still_running, live}}
      true -> Process.sleep(100); wait_daemons_gone(live, opts, dl)
    end
  end

  # Session.Server reads jsid from here and attaches it (the TS host kept it in session_file)
  defp write_jsid(home, jsid) do
    f = Path.join(home, "polianka-session.json")
    old = case TsTopic.read_json(f) do {:ok, m} -> m; _ -> %{} end
    File.write!(f, JSON.encode!(Map.merge(old, %{"jsid" => jsid, "working" => false})))
  end

  defp run_dir(opts, home) do
    base = opts[:run_root] || Path.join(System.tmp_dir!(), "pe-adopt")
    Path.join(base, :crypto.hash(:sha256, home) |> Base.encode16(case: :lower) |> binary_part(0, 10))
  end

  defp wait_live(rt, ids, dl, res) do
    ss = Runtime.sessions(rt)
    failed = for id <- ids, ss[id]["status"] == "failed", do: {id, ss[id]["error"]}
    errored = for id <- ids, match?(%{status: :errored}, safe(fn -> Polianka.Session.Server.info(id) end)), do: id
    cond do
      failed != [] -> {:error, {:adopt_failed, failed}}
      errored != [] -> {:error, {:attach_failed, errored}}
      Enum.all?(ids, &(ss[&1]["status"] == "live")) and attached?(ids) -> {:ok, res}
      past?(dl) ->
        pending = for id <- ids, ss[id]["status"] != "live" or not attached?([id]),
                      do: {id, ss[id]["status"], safe(fn -> Polianka.Session.Server.info(id).status end)}
        Logger.warning("adopt: sessions not live in time: #{inspect(pending)}")
        {:error, {:adopt_timeout, pending}}
      true -> Process.sleep(200); wait_live(rt, ids, dl, res)
    end
  end

  # live in the runtime and, when a real Session.Server runs, attached (idle)
  defp attached?(ids) do
    Enum.all?(ids, fn id ->
      case safe(fn -> Polianka.Session.Server.info(id) end) do
        nil -> true
        %{status: s} -> s in [:idle, :working]
      end
    end)
  end

  defp launch_root(t, rec, opts, dl) do
    r =
      case {opts[:ts_launch], rec["root"], aside(t)} do
        {f, _, _} when is_function(f, 2) -> f.(t.folder, t.slug)
        # a terminal that stepped aside (or watches the hub's daemon) resumes the root itself, same pid
        {_, _, %{"pid" => pid, "mode" => m}} when m in ["aside", "attached"] -> {:ok, pid}
        {_, nil, _} -> :no_root
        _ -> relaunch_recorded(t, rec["root"])
      end
    case r do
      :no_root -> {:ok, :no_root_to_relaunch}
      {:ok, pid} when is_integer(pid) -> wait_root(rec["lock"], pid, dl)
      {:ok, other} -> {:error, {:relaunch_no_pid, other}}
      e -> e
    end
  end

  # the recorded root command, detached (setsid), its pid written by the shell
  # that execs it so we accept exactly that root
  defp relaunch_recorded(t, root) do
    pidf = Path.join(t.home, "root-relaunch.pid")
    log = Path.join(t.home, "root-relaunch.log")
    File.rm(pidf)
    env = Enum.map_join(relaunch_env(root["env"]), " ", fn {k, v} -> shq("#{k}=#{v}") end)
    inner = "echo $$ > #{shq(pidf)}; exec #{Enum.map_join(headless(root["argv"]), " ", &shq/1)}"
    sh = "cd #{shq(root["cwd"])} && exec env -i #{env} setsid -f sh -c #{shq(inner)} >> #{shq(log)} 2>&1 < /dev/null"
    with {:ok, {_, 0}} <- cmd("sh", ["-c", sh]),
         {:ok, pid} <- read_pid(pidf, deadline(timeout_ms: @cmd_ms)) do
      {:ok, pid}
    else
      {:ok, {out, c}} -> {:error, {:relaunch_failed, c, out}}
      e -> e
    end
  end

  defp read_pid(f, dl) do
    with {:ok, b} <- File.read(f), {p, _} <- Integer.parse(String.trim(b)) do
      {:ok, p}
    else
      _ -> if past?(dl), do: {:error, :relaunch_no_pid}, else: (Process.sleep(50); read_pid(f, dl))
    end
  end

  defp wait_root(lock, pid, dl) do
    l = Lock.read(lock)
    cond do
      is_map(l) and l["pid"] == pid and not Lock.stale?(l) -> {:ok, pid}
      TsTopic.live_pid(pid) == nil -> {:error, {:root_exited, pid}}
      past?(dl) -> {:error, :root_start_timeout}
      true -> Process.sleep(250); wait_root(lock, pid, dl)
    end
  end

  # ------------------------------------------------------------ helpers

  defp adopt_file(t), do: Path.join(t.home, @adopt_file)

  # the record holds the root's environment (tokens): 0600, atomic
  defp save(t, rec) do
    f = adopt_file(t)
    tmp = "#{f}.#{System.unique_integer([:positive])}.tmp"
    with :ok <- File.write(tmp, ""), :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, JSON.encode!(rec)), do: File.rename(tmp, f)
  end

  defp setrt(rt, topic, v, force),
    do: accepted(Runtime.handle(rt, %{"op" => "set_runtime", "topic" => topic, "runtime" => v, "actor" => "adopt", "force" => force}))

  # an external program with a deadline (§13a)
  defp cmd(exe, args, ms \\ @cmd_ms) do
    task = Task.async(fn -> System.cmd(exe, args, stderr_to_stdout: true) end)
    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, r} -> {:ok, r}
      _ -> {:error, {:timeout, exe}}
    end
  end

  defp ok_or(:ok, _), do: :ok
  defp ok_or({:ok, _} = r, _), do: r
  defp ok_or(:error, tag), do: {:error, tag}
  defp ok_or({:error, e}, tag), do: {:error, {tag, e}}
  defp ok_or(_, tag), do: {:error, tag}

  defp accepted(%{"accepted" => true}), do: :ok
  defp accepted(r), do: {:error, r["error"] || r}
  # the TS launcher waits while a switch is under way; a root the switch relaunches
  # (rollback) IS that switch and must not wait on it
  @doc false
  def relaunch_env(env), do: Map.put(env || %{}, "POLIANKA_ADOPT_RELAUNCH", "1")
  # a relaunched root has no terminal: an interactive (TUI) root's argv would quit at once
  @doc false
  def headless(argv), do: if("--headless" in argv, do: argv, else: argv ++ ["--headless"])

  defp switch_deadline(opts, dl),
    do: max(dl, System.monotonic_time(:millisecond) + (opts[:switch_timeout_ms] || @switch_timeout))

  defp deadline(opts), do: System.monotonic_time(:millisecond) + (opts[:timeout_ms] || @timeout)
  defp past?(d), do: System.monotonic_time(:millisecond) > d
  defp safe(f), do: (try do f.() catch _, _ -> nil end)
  defp split0(b), do: b |> String.split(<<0>>, trim: true)
  defp pad({k}), do: {k, ""}
  defp pad(kv), do: kv
  defp shq(s), do: "'" <> String.replace(to_string(s), "'", "'\\''") <> "'"
  defp reject_nil(m), do: m |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()
end
