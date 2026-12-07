defmodule Polianka.Edge.Runtime.Launch do
  @moduledoc false
  # Moved verbatim from Runtime (step 03): the checks below are disabled for the moved code, split planned in step 16.
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Access.Bounds
  alias Polianka.Root.PromptsRt
  alias Polianka.Sandbox.Session
  alias Polianka.Worktrees.Git
  require Logger
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Fs
  alias Polianka.Records.{Kinds, Switch}
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.{LaunchCheck, LaunchHome, Models, Parked}
  alias Polianka.Edge.Runtime.Sessions
  alias Polianka.Edge.Runtime.TopicFolder
  alias Polianka.Edge.TopicEdge
  # a manager's prompt refresh is only a hint: never let a slow root view hold this process (and every
  # command queued behind it) for the whole call; a refresh that timed out rides the next message
  @view_ms 750
  # the manager's prompt view is cached (prompt_view/2): an older view is refreshed in the background
  @view_ttl 1_000
  @live ~w(starting live)

  # worktree + start + task card, off the GenServer; result back as {:spawned, sid, attrs}
  @doc false
  def launch(st, s, first?, extra \\ []) do
    # no launch (worktree, daemon, first prompt) while the topic's jcode is not attached: the session stays as it is
    if Polianka.Edge.Runtime.Lease.attached?(st) do
      launch_attached(st, s, first?, extra)
    else
      Logger.info("edge runtime: #{s["id"]} launch skipped, topic #{st.topic} is not attached")
      st
    end
  end

  defp launch_attached(st, s, first?, extra) do
    # what is to follow the launch waits in the session's queue (behind its task card), released once it is live
    st = Enum.reduce(extra, st, &Parked.park(&2, s["id"], &1))
    me = self()
    root = st.roots[s["topic"]]
    kids = Runtime.root_children(st, s["topic"])

    # session_opts/2 and topic_repo/3 touch the filesystem (home seeding, .git stats, sandbox
    # bounds on NFS): they run in the task, not in this process that every command goes through
    Task.Supervisor.start_child(Polianka.Tasks, fn -> launch_job(st, s, first?, root, kids, me) end)

    st
  end

  defp launch_attempt(st, s, root, kids) do
    o = st.o
    repo = topic_repo(o, st, s)
    s = TopicFolder.carry(s, repo[:repo], o[:repo])
    opts0 = session_opts(st, s)

    with {:ok, cwd} <- workdir(repo, st.root, s),
         :ok <- LaunchCheck.cwd(s, cwd),
         :ok <- write_task_md(s, cwd, ledger_slice(root, kids, s), session_repo(repo, s)),
         opts = launch_opts(opts0, st, s, cwd),
         :ok <- LaunchCheck.run(s, opts),
         {:ok, _} <- started(Runtime.start_fun(o).(opts)) do
      {:ok, cwd}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    k, e -> {:error, "#{k}: #{inspect(e, limit: 10)}"}
  end

  defp launch_job(st, s, first?, root, kids, me) do
    sid = s["id"]
    attempt = fn -> launch_attempt(st, s, root, kids) end

    # several spawns at once (a restart, a burst of builds) can time out on a busy host (NFS worktree prep,
    # daemon start); a failed launch is retried on its own checkout before it is declared failed
    r =
      case launch_start(st, s, attempt) do
        {:ok, cwd} -> launch_first_prompts(st, s, first?, me, cwd)
        e -> e
      end

    with {:error, e} <- r do
      Logger.warning("edge runtime: spawn #{sid} failed: #{inspect(e)}")
      # H3: the messages that were to follow the launch stay parked in its queue and go out with its next start
      TopicEdge.notify(
        st.inst,
        s["topic"] || "",
        me,
        {:spawned, sid, %{"status" => "failed", "error" => inspect(e, limit: 10)}}
      )
    end
  end

  defp launch_first_prompts(st, s, first?, me, cwd) do
    sid = s["id"]
    m = Runtime.mod(st)
    # J46: a spawn's model/thinking (an adopted session: the ones the TS host ran it with)
    Models.restore_model(st, m, sid, s, if(first?, do: "spawn", else: "replay"))
    # the task card is the first prompt: sent before the session goes live, so a message
    # that arrived while it was starting (queued, flushed on :spawned) lands after it
    if first? and is_map(s["spawn"]) and s["spawn"]["task"] not in [nil, ""],
      do: m.send_message(sid, Prompts.task_card(s["name"], s["spawn"]))

    TopicEdge.notify(st.inst, s["topic"] || "", me, {:spawned, sid, %{"cwd" => cwd, "status" => "live"}})
    Parked.release(sid)
    :ok
  rescue
    e -> {:error, Exception.message(e)}
  catch
    k, e -> {:error, "#{k}: #{inspect(e, limit: 10)}"}
  end

  # records lane A (issues 8/10): with `session_run` new on the topic and this machine's Machine.Daemon running, the
  # start goes through its guards (lease, one daemon per session, failed starts counted and quarantined): one
  # attempt, no blind retry. No daemon here, or a daemon that does not answer: logged, and the old retries run.
  defp launch_start(st, s, attempt) do
    o = st.o
    old = fn -> launch_retry(s["id"], attempt, o[:launch_attempts] || 4, o[:launch_backoff_ms] || 5_000) end

    case daemon_for(st, s) do
      nil -> old.()
      daemon -> daemon_start(daemon, s["id"], attempt, old)
    end
  end

  defp daemon_for(st, s) do
    store = st.o |> List.wrap() |> records_store() |> Keyword.get(:records_store)
    daemon = Keyword.get(List.wrap(st.o), :daemon, Polianka.Machine.Daemon)

    cond do
      not (store && is_binary(s["topic"]) && Switch.mode(store, "session_run", s["topic"]) == "new") ->
        nil

      GenServer.whereis(daemon) ->
        daemon

      true ->
        Logger.info("edge runtime: #{s["id"]} session_run is new but no machine daemon runs here; old launch")
        nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:launch_daemon_for, kind, reason, nil)
  end

  defp daemon_start(daemon, sid, attempt, old) do
    key = {__MODULE__, :launched, sid}

    start = fn ->
      r = attempt.()
      with {:ok, cwd} <- r, do: Process.put(key, cwd)
      r
    end

    go = fn -> Polianka.Machine.Daemon.start_session(sid, server: daemon, start: start) end

    r =
      case go.() do
        # the runtime launches only a session it does not hold live: a daemon still marked running is one whose
        # exit was never reported (nothing tells the guard), so it is marked gone and the start tried once more
        {:error, :running} -> with(:ok <- Polianka.Machine.Daemon.exited(sid, "relaunch", daemon), do: go.())
        r -> r
      end

    case {r, Process.delete(key)} do
      {:ok, cwd} when is_binary(cwd) -> {:ok, cwd}
      {{:error, e}, _} -> {:error, e}
      {other, _} -> {:error, other}
    end
  catch
    :exit, reason ->
      # the daemon went away mid-call: a start that already ran stands, else the old path starts it
      case Process.delete({__MODULE__, :launched, sid}) do
        cwd when is_binary(cwd) ->
          {:ok, cwd}

        _ ->
          Logger.warning("edge runtime: #{sid} machine daemon failed (#{inspect(reason, limit: 10)}); old launch")
          old.()
      end
  end

  @doc false
  def launch_retry(sid, fun, attempts, backoff, n \\ 1) do
    case fun.() do
      {:error, e} when n < attempts ->
        wait = backoff * n

        Logger.warning(
          "edge runtime: spawn #{sid} attempt #{n}/#{attempts} failed: #{inspect(e, limit: 10)}; retrying in #{wait} ms"
        )

        Process.sleep(wait)
        launch_retry(sid, fun, attempts, backoff, n + 1)

      r ->
        r
    end
  end

  @doc false
  defdelegate write_task_md(s, cwd, ledger \\ nil, repo \\ nil), to: Polianka.Edge.Runtime.TaskCard
  @doc false
  defdelegate ledger_slice(root, kids, s), to: Polianka.Edge.Runtime.TaskCard
  @doc false
  defdelegate task_md_path(s, cwd), to: Polianka.Edge.Runtime.TaskCard

  @doc false
  def started({:ok, pid}), do: {:ok, pid}
  def started({:error, {:already_started, pid}}), do: {:ok, pid}
  def started(e), do: {:error, e}

  @doc false
  def workdir(o, root, s) do
    repo = session_repo(o, s)

    cond do
      is_binary(s["cwd"]) ->
        {:ok, s["cwd"]}

      # a build session gets its own tree of its repo: <repo>/dev/worktrees/<name> on polianka/wt/<topic>/<name>
      repo && tree_session?(s, repo) ->
        build_tree(o, repo, s)

      # research, audit and review sessions get no tree: they work in their folder <repo>/dev/sessions/<name>
      repo && s["role"] not in ["manager", "root"] ->
        d = Path.join([repo, "dev/sessions", s["name"] || s["id"]])
        Fs.mkdir_p!(d)
        {:ok, d}

      repo ->
        {:ok, repo}

      o[:cwd] ->
        {:ok, o[:cwd]}

      true ->
        d = Path.join([root, "work", s["id"]])
        Fs.mkdir_p!(d)
        {:ok, d}
    end
  end

  # the repo a session works in: the one its spawn named, else the topic's
  @doc false
  def session_repo(o, s) do
    case s["repo"] || get_in(s, ["spawn", "repo"]) do
      r when is_binary(r) and r != "" -> r
      _ -> o[:repo]
    end
  end

  # build sessions get a tree of their repo (rule 3); manager and root read the checkout; the rest have no tree
  @doc false
  def tree_session?(s, repo) do
    is_binary(repo) and s["role"] not in ["manager", "root"] and not is_binary(s["cwd"]) and
      Polianka.Settings.launch_family(s) == "build" and s["folder_only"] != true
  end

  @doc false
  def session_folder?(s, repo) do
    is_binary(repo) and s["role"] not in ["manager", "root"] and not is_binary(s["cwd"]) and
      not tree_session?(s, repo)
  end

  @doc false
  def build_tree(o, repo, s) do
    # the name is chosen from the folder's owner records and then created: two spawns asking for the same name
    # must not both see it free, so choose and create under one lock
    key = {{:build_tree, repo, s["name"] || s["id"]}, self()}

    # when the lock cannot be had the launch fails as retryable: building without it would bring back the race
    case :global.trans(key, fn -> build_tree_locked(o, repo, s) end, [node()], o[:tree_lock_retries] || 200) do
      :aborted -> {:error, "busy: another launch is making a tree of this name; retry"}
      r -> r
    end
  end

  defp build_tree_locked(o, repo, s) do
    dir = Path.join(repo, "dev/worktrees")
    name = tree_name(dir, s)
    dest = Path.join(dir, name)
    branch = "polianka/wt/#{s["topic"]}/#{name}"

    made =
      cond do
        # a launch that failed after its worktree was made (the cwd was never saved) is retried on the
        # same checkout, not refused with :dest_exists
        File.exists?(Path.join(dest, ".git")) ->
          {:ok, dest}

        true ->
          case o[:worktree] do
            f when is_function(f, 3) -> f.(repo, dest, branch)
            nil -> worktree(repo, dest, branch)
          end
      end

    with {:ok, p} <- made do
      Git.write_owner(p, s["id"], s["topic"])
      # the same links, node-local _build and seed that hub_worktree create gives a tree
      prepare_tree(repo, p, name, s["topic"], o)
      {:ok, p}
    end
  end

  # a failure here must not fail the launch: the session runs without the links, as before
  defp prepare_tree(repo, p, name, topic, o) do
    case o[:prepare_tree] do
      f when is_function(f, 4) -> f.(repo, p, name, topic)
      nil -> Polianka.Tools.Worktree.Lifecycle.prepare_tree(repo, p, name, topic)
    end
  rescue
    e ->
      Logger.warning("prepare_tree failed for #{name}: #{Exception.message(e)}")
      :error
  end

  # a tree is named after its session when that is a slug and no other session owns the name; else the id
  @doc false
  def tree_name(dir, s) do
    name = s["name"]

    if is_binary(name) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, name) and
         Git.owner(Path.join(dir, name)) in [nil, s["id"]],
       do: name,
       else: s["id"]
  end

  @doc false
  def worktree(repo, dest, branch) do
    case Polianka.Worktrees.spawn(repo, dest, branch, owner: Process.whereis(Runtime) || self(), timeout: 180_000) do
      {:ok, %{path: p}} ->
        {:ok, p}

      {:pending, h} ->
        case Polianka.Worktrees.await(repo, h, 300_000) do
          {:ok, %{path: p}} -> {:ok, p}
          {:ok, _} -> {:ok, dest}
          e -> e
        end

      e ->
        e
    end
  end

  # The daemon options once the working folder is known. A session that had no saved cwd (its first launch) has no
  # sandbox input yet (session_opts builds it only for a known cwd) and would run with the default access: build it
  # now from its own access record and the folder just made.
  @doc false
  def launch_opts(opts0, st, s, cwd) do
    s = Map.put(s, "cwd", cwd)

    if opts0[:cwd] do
      opts0 |> Keyword.put(:cwd, cwd) |> with_policy(st, s, cwd)
    else
      {opts, sbx} = late_sandbox(opts0, st.o, s, cwd)
      with_policy(opts, st, s, cwd, true, sbx)
    end
  end

  @doc false
  def late_sandbox(opts0, o, s, cwd) do
    s = Map.put(s, "cwd", cwd)
    sbx = sandbox_opts(o, s, opts0, sbx_root(nil, s) || s["repo"])
    opts = Keyword.put(opts0, :cwd, cwd)
    {if(sbx, do: Keyword.put(opts, :sandbox, Session.input(sbx)), else: opts), sbx}
  end

  @doc false
  def session_opts(st, s) do
    o = st.o
    # test seam: a slow session setup (folder, policy, sandbox) stands in for slow file work
    if f = o[:session_prep], do: f.(s)
    # a child of an adopted (TS-started) topic gets its own jcode home under the
    # manager's (like TS: <root home>/sessions/polianka/<sid>/jcode/home) seeded with the
    # manager's provider login, and its own daemon, so its own sandbox and access apply.
    # (Sharing the manager's daemon gave every worker the manager's read-only sandbox.)
    mgr = if s["home"] == nil and s["role"] not in ["manager", "root"], do: legacy_home_layout(st, s["topic"])

    {home, run} =
      cond do
        s["home"] -> {s["home"], s["run"] || default_run(st)}
        mgr -> child_home(mgr, s)
        child?(s) -> child_home(%{"home" => edge_home(st)}, s)
        true -> {o[:home] || Path.join(st.root, "home"), s["run"] || default_run(st)}
      end

    Fs.mkdir_p!(home)
    Models.pin_manager_effort(home, s)
    s = if mgr && s["cwd"] == nil && is_binary(mgr["cwd"]), do: Map.put(s, "cwd", mgr["cwd"]), else: s

    base = [
      id: s["id"],
      topic: s["topic"],
      role: s["role"],
      home: home,
      run: run,
      jcode_bin: o[:jcode_bin],
      cwd: s["cwd"],
      repo: session_repo(o, s),
      adopted: if(s["adopted"], do: true)
    ]

    troot = sbx_root(mgr, s)
    sbx = if s["cwd"], do: sandbox_opts(o, s, base, troot)
    base = if s["cwd"], do: with_policy(base, st, s, s["cwd"], false, sbx), else: base
    base = if s["cwd"], do: Keyword.put(base, :sandbox, sbx && Session.input(sbx)), else: base
    Keyword.merge(base, o[:session_opts] || []) |> Enum.reject(fn {_, v} -> v == nil end)
  end

  @doc """
  Home and run dir of a child of an adopted topic: `<manager home>/sessions/polianka/<sid>/jcode/home`
  seeded from the manager's home (login symlinks, config.toml), and a short run dir in tmp.
  A child that already ran inside the manager's home (state file there) is moved: its state file
  and jcode session files are copied over, so it keeps its jcode session.
  """
  def child_home(mgr, s) do
    home = child_home_path(mgr["home"], s)
    Fs.mkdir_p!(home)
    seed_home(mgr["home"], home)
    Models.pin_effort(home, Models.launch_effort(s))
    move_shared_state(mgr["home"], home, s["id"])
    {home, short_run(home)}
  end

  @doc false
  defdelegate short_run(home), to: LaunchHome

  @doc false
  defdelegate seed_home(from, to), to: LaunchHome

  @doc false
  defdelegate move_shared_state(from, to, id), to: LaunchHome

  # the daemon's sandbox (config :polianka, :sandbox): its access, the worktree as repo;
  # a manager without an access spec writes nothing (like its policy)
  # workers of an adopted topic get worktrees of the manager's checkout, a folder topic's its folder (TopicFolder)
  @doc false
  def topic_repo(o, st, s) do
    with true <- !o[:repo] and s["role"] not in ["manager", "root"],
         dir when is_binary(dir) <- TopicFolder.dir(st, s["topic"]) do
      Keyword.put(o, :repo, dir)
    else
      _ -> o
    end
  end

  @doc false
  def edge_home(st), do: st.o[:home] || Path.join(st.root, "home")

  # a session's jcode home without side effects (child_home/2 creates and seeds it)
  @doc false
  def home_of(st, s) do
    mgr = if child?(s), do: legacy_home_layout(st, s["topic"])

    cond do
      s["home"] -> s["home"]
      mgr -> child_home_path(mgr["home"], s)
      child?(s) -> child_home_path(edge_home(st), s)
      true -> edge_home(st)
    end
  end

  @doc false
  def swarm?(st, sid) do
    s = row(st, sid)
    Polianka.Session.Server.live_swarm?(%{home: home_of(st, s), jsid: s["jsid"]})
  end

  # a stale-build relaunch waits until no session on its run is busy, no child process runs in the run
  # dir and no swarm helper runs: a turn, ask, background task, child or helper is never cut
  @doc false
  def run_quiet?(st, sid) do
    case row(st, sid) do
      %{} = s ->
        dir = run_of(st, s)
        peers = for {p, ps} <- rows(st), ps["status"] in @live, run_of(st, ps) == dir, do: p

        not Enum.any?(peers, &Sessions.busy?(st, &1)) and Polianka.Jcode.Builds.blocking_procs(dir) == [] and
          not Enum.any?(peers, &swarm?(st, &1))

      _ ->
        true
    end
  end

  # a session's daemon run dir without side effects (for tmp cleanup grouping)
  @doc false
  def run_of(st, s) do
    cond do
      s["run"] -> s["run"]
      not child?(s) -> default_run(st)
      mgr = legacy_home_layout(st, s["topic"]) -> short_run(child_home_path(mgr["home"], s))
      true -> short_run(child_home_path(edge_home(st), s))
    end
  end

  @doc false
  def child_home_path(base, s), do: Path.join([base, "sessions", "polianka", s["id"], "jcode", "home"])

  @doc false
  def with_runs(st), do: for(s <- Map.values(rows(st)), do: Map.put(s, "run", run_of(st, s)))

  # Sessions the retired TS hand-over brought in keep their own home/run (flag adopted == true) on the manager;
  # their children live under that home. Rows written before the retirement still carry it.
  @doc false
  def legacy_home_layout(st, topic) do
    Enum.find_value(rows(st), fn {_, m} ->
      if m["topic"] == topic && m["role"] in ["manager", "root"] && m["adopted"] == true && is_binary(m["home"]) &&
           is_binary(m["run"]) && m["status"] not in ["released", "stopped"], do: m
    end)
  end

  # daemon run dir: `:run` or `<root>/run`, unless that path is too long for the
  # api socket (Unix socket paths are capped at 108 bytes): then a short dir in tmp
  @doc false
  def default_run(st) do
    run = st.o[:run] || Path.join(st.root, "run")

    if byte_size(Path.join(run, "jcode-api.sock")) < 100,
      do: run,
      else:
        Path.join([
          System.tmp_dir!(),
          "pe-edge",
          :crypto.hash(:sha256, run) |> Base.encode16(case: :lower) |> binary_part(0, 12)
        ])
  end

  @doc """
  R53 (TS root.ts hello `capabilities`): what this edge reports to the hub for its native topics:
  stream + query, and `sandbox.bwrap` when sessions run sandboxed, else `sandbox.off`.
  """
  def capabilities, do: ["stream", "query", if(Session.enabled?(), do: "sandbox.bwrap", else: "sandbox.off")]

  # the topic folder: an adopted topic's manager cwd, else the nearest folder with .pi/hub.json
  @doc false
  def sbx_root(mgr, s) do
    case mgr do
      %{"cwd" => c} when is_binary(c) -> c
      _ -> s["cwd"] && Polianka.Session.Server.topic_folder(s["cwd"])
    end
  end

  # relative access entries resolve against the topic folder (TS), not the child's worktree;
  # the session's own dev/sessions/<name> (topic folder and cwd) is always writable
  @doc false
  def sandbox(o, s, base, troot) do
    if opts = sandbox_opts(o, s, base, troot), do: Session.input(opts)
  end

  # the sandbox input options of a launch (nil when sandboxing is off): the one source of the sandbox
  # bind list (`Session.input/1`) and of the tool gate's write roots (`with_policy/5`)
  @doc false
  def sandbox_opts(o, s, base, troot) do
    if Session.enabled?() do
      access =
        cond do
          is_map(s["access"]) -> s["access"]
          s["role"] in ["manager", "root"] -> %{"write" => false}
          true -> %{}
        end

      # Rule 1: a write session launches inside the whole topic bounds, so nothing in them is requested
      access =
        Bounds.launch_access(
          access,
          Polianka.Settings.launch_family(s),
          s["role"],
          Bounds.of_topic(s["topic"]),
          troot,
          s["cwd"]
        )

      [
        id: s["id"],
        access: access,
        repo: troot || s["cwd"],
        cwd: s["cwd"],
        home: base[:home],
        run: base[:run],
        role: s["role"],
        name: s["name"],
        topic_root: troot,
        git_repos: Enum.reject([session_repo(o, s)], &is_nil/1),
        worktree_dirs: worktree_dirs(access, troot, s["topic"], session_repo(o, s)),
        worktree_topic: s["topic"]
      ]
    end
  end

  # hub_worktree create puts worktrees in <repo>/dev/worktrees of the topic folder's repo or an
  # approved project root: those dirs are bound writable up front, so a new worktree is
  # writable at once, with no access card and no relaunch (sessions that may write at all)
  @doc false
  def worktree_dirs(access, troot, topic, repo \\ nil) do
    if is_map(access) and access["write"] == false do
      []
    else
      roots =
        try do
          if is_binary(topic), do: Polianka.ProjectRoots.for_topic(topic), else: []
        rescue
          e -> Polianka.Safe.fallback(:launch_worktree_dirs, :error, e, [])
        end

      ([troot, repo] ++ roots)
      |> Enum.filter(&(is_binary(&1) and File.exists?(Path.join(&1, ".git"))))
      |> Enum.map(&Polianka.Tools.Worktree.wt_dir/1)
      |> Enum.uniq()
    end
  end

  # prompt? false: policy only (runtime process); the prompt is added by with_prompt/3 in a task
  @doc false
  def with_policy(opts, st, s, cwd, prompt? \\ true, sandbox_opts \\ nil) do
    o = st.o

    # a launch that built its sandbox input already has the record's write list: keep it for the gate
    writes =
      case opts[:policy] do
        %{writes: w} when is_list(w) and sandbox_opts == nil -> w
        _ -> Polianka.Guard.Policy.launch_writes(s, cwd, sandbox_opts)
      end

    # the session's checkout and home: without them the gate cannot tell a file in the repo from a data dir, and its
    # protected-path and tracked-file checks never run
    p = Map.merge(%{writes: writes, repo: cwd, home: opts[:home]}, o[:policy] || %{})
    opts = Keyword.put(opts, :policy, p)
    if prompt?, do: with_prompt(opts, st, s), else: opts
  end

  @doc false
  def with_prompt(opts, st, s) do
    case opts[:policy] do
      %{} = p -> Keyword.put(opts, :policy, Map.put(p, :system_prompt_append, system_prompt(st, s)))
      _ -> opts
    end
  end

  # the TS compose layering when the topic has a root, else the plain role prompt
  # Reads the topic's cached root view (rebuilt in the background, see handle_cast {:view_refresh, _}), so a
  # manager's message never waits on the root server. The view is at most one message old.
  @doc false
  def prompt_view(st, s) do
    topic = s["topic"]

    case mget(st.mirror, {:view, topic}) do
      {view, at} when is_map(view) ->
        if now() - at > @view_ttl, do: request_view(st, topic)
        view |> with_autonomy(st, s) |> with_record_modes(st, s)

      _ ->
        request_view(st, topic)
        nil
    end
  end

  # the view now, for the launch path (system_prompt/1), which needs it before the session starts
  @doc false
  def prompt_view_sync(st, s) do
    with root when is_pid(root) <- st.roots[s["topic"]],
         view when is_map(view) <-
           (try do
              Polianka.Root.Server.root_view(root, Runtime.root_children(st, s["topic"]), @view_ms)
            catch
              :exit, _ -> nil
            end) do
      mput(st.mirror, {:view, s["topic"]}, {view, now()})
      view |> with_autonomy(st, s) |> with_record_modes(st, s)
    end
  end

  @doc false
  def request_view(st, topic) do
    t = now()

    case mget(st.mirror, {:view_asked, topic}) do
      at when is_integer(at) and t - at < @view_ttl ->
        :ok

      _ ->
        mput(st.mirror, {:view_asked, topic}, t)
        GenServer.cast(st.server, {:view_refresh, topic})
    end

    nil
  end

  # TS autonomyFor(sid): the session's effective level (topic and session), not the ASSUME default
  @doc false
  def with_autonomy(view, st, s) do
    Map.update(
      view,
      "autonomy",
      %{s["id"] => Sessions.effective_autonomy(st, s)},
      &Map.put(&1 || %{}, s["id"], Sessions.effective_autonomy(st, s))
    )
  end

  # TS index.ts before_agent_start recomposes the manager's prompt each turn. system_prompt_append
  # is fixed at launch here, so a turn whose ledger card / obligations / presence moved since the
  # last delivery carries them as a refresh notice ahead of the message.
  @doc false
  def dyn_sections(st, s) do
    with view when is_map(view) <- prompt_view(st, s) do
      Polianka.Safe.run(:dyn_sections, fn -> PromptsRt.dynamic_for(view, s["id"]) end, nil)
    else
      _ -> nil
    end
  end

  @doc false
  def with_prompt_refresh(st, sid, %{"message" => msg} = r) when is_binary(msg) do
    s = row(st, sid)

    with true <- manager?(s) and r["type"] in ["prompt", "follow_up", nil],
         dyn when is_binary(dyn) <- dyn_sections(st, s),
         false <- mget(st.mirror, {:dyn_sent, sid}) == dyn_sig(dyn) do
      mput(st.mirror, {:dyn_sent, sid}, dyn_sig(dyn))
      put_refresh(r, dyn)
    else
      _ -> r
    end
  end

  def with_prompt_refresh(_st, _sid, r), do: r

  @doc false
  # the refresh rides as a separate jcode system reminder on the same send (one turn): the model reads
  # it, but it is never part of Lili's message, so her bubble (and the transcript) show only her text
  def put_refresh(r, dyn) do
    note =
      Polianka.Notice.compact(
        "[polianka prompt_refresh] Your ledger card and presence changed since your system prompt; these replace it:\n" <>
          dyn
      )

    Map.put(r, "reminder", note)
  end

  @doc false
  # what counts as a change of the dynamic sections: waits' ages ("· 6m") tick every minute and
  # must not re-send the refresh in front of every message
  def dyn_sig(dyn), do: Regex.replace(~r/ · \d+[smhd](?:\d+m)?(?= \()/u, dyn, "")

  @doc false
  def system_prompt(st, s) do
    with view when is_map(view) <- prompt_view_sync(st, s),
         _ =
           if(manager?(s),
             do:
               Polianka.Safe.run(
                 :dyn_sent,
                 fn -> mput(st.mirror, {:dyn_sent, s["id"]}, dyn_sig(PromptsRt.dynamic_for(view, s["id"]))) end,
                 :ok
               )
           ),
         read = fn _ ->
           if is_binary(s["cwd"]),
             do:
               (case File.read(task_md_path(s, s["cwd"])) do
                  {:ok, t} -> t
                  _ -> nil
                end)
         end,
         {:ok, text, _} <-
           (try do
              Prompts.compose(view, s["id"], st.o |> List.wrap() |> Keyword.put(:read_task, read) |> records_store())
            rescue
              e -> {:error, e}
            end) do
      text
    else
      {:error, e} ->
        Logger.warning(
          "edge runtime: prompt compose #{s["id"]}: #{if is_exception(e), do: Exception.message(e), else: inspect(e)}; role prompt used"
        )

        Prompts.for_role(s["role"], st.o)

      _ ->
        Prompts.for_role(s["role"], st.o)
    end
  end

  # c12 K6 (lane K): the topic's switch modes ride in the view as "record_modes" (every kind, "old" unless its switch
  # record says otherwise; all "old" under rollback), read at each use, so the per-turn sections
  # (`PromptsRt.dynamic_for/2`, presence) follow a flip from the next turn. A store that cannot be read gives "old".
  @doc false
  def with_record_modes(view, st, s) when is_map(view) do
    old = Map.new(Kinds.names(), &{&1, "old"})
    Map.put(view, "record_modes", Map.merge(old, switch_modes(st, s["topic"])))
  end

  def with_record_modes(view, _st, _s), do: view

  defp switch_modes(st, topic) do
    store = st.o |> List.wrap() |> records_store() |> Keyword.get(:records_store)

    if store && is_binary(topic) && not Switch.rollback?(),
      do: Map.get(Switch.table(store, topic), topic, %{}),
      else: %{}
  catch
    kind, reason -> Polianka.Safe.fallback(:launch_switch_modes, kind, reason, %{})
  end

  # c12 (lane K): the records store whose switch records pick the prompt rule texts; `:records_store` in the
  # runtime opts wins, else this node's EventStore when running. No store: every rule stays "old".
  defp records_store(o) do
    Keyword.put_new_lazy(o, :records_store, fn -> Process.whereis(Polianka.EventStore) && Polianka.EventStore end)
  end

  # The owner's watch scope: {:ok, %{sandbox: input | nil, roots: [path]}}, or {:error, why} naming the step that
  # failed. A sandboxed check is refused with that reason, never a bare "unknown".
  @doc false
  def host_scope(st, o) do
    case row(st, o) do
      %{"cwd" => cwd} = s when is_binary(cwd) ->
        with {:ok, run, sbx} <- scope_sandbox(st, o, s),
             do: {:ok, %{sandbox: sbx, roots: scope_roots(run, sbx, cwd, s)}}

      %{} ->
        {:error, "session #{o} has no folder (cwd) in the hub"}

      _ ->
        {:error, "the runtime holds no record of session #{o}"}
    end
  rescue
    e -> {:error, "its scope could not be read (#{Exception.message(e)})"}
  end

  # the answer of a deferred host_scope call (Defer): the job's value, or the reason the job itself failed
  @doc false
  def host_scoped(st, {:done, scope}), do: {scope, st}
  def host_scoped(st, {:error, cause}), do: {{:error, "its scope could not be read (#{inspect(cause, limit: 5)})"}, st}

  # the run dir and sandbox input: the live server's when it holds both; otherwise rebuilt from the session's
  # launch options (its access record), so a server that lost its sandbox input still checks sandboxed
  @doc false
  def scope_sandbox(st, o, s) do
    # a slow session server gets 1 s, then the launch options answer: a watch check never waits on it for 5 s
    case Answers.quick_info(Runtime.mod(st), o, 1_000) do
      %{run: run, sandbox: %{} = sbx} when is_binary(run) -> {:ok, run, sbx}
      _ -> rebuilt_sandbox(st, s)
    end
  end

  @doc false
  def rebuilt_sandbox(st, s) do
    opts = session_opts(st, s)
    run = opts[:run]
    sbx = Polianka.Session.Server.sandbox_input(opts)

    cond do
      not is_binary(run) ->
        {:error, "its run dir is not set"}

      sbx == nil and Session.enabled?() and not Session.none_allowed?(s["role"]) ->
        {:error, "its sandbox input is missing (sandboxing is on, role #{s["role"] || "child"})"}

      true ->
        {:ok, run, sbx}
    end
  rescue
    e -> {:error, "its launch options could not be built (#{Exception.message(e)})"}
  end

  @doc false
  def scope_roots(run, sbx, cwd, s) do
    # one source: Polianka.Access (the session's record, sandbox.json, plus its own folders; without a record the
    # defaults cover a session launched before records existed)
    rec = Polianka.Safe.run(:access_read, fn -> Polianka.Access.read(run) end, nil)

    Polianka.Access.host_roots(rec, %{
      cwd: cwd,
      name: s["name"],
      run: run,
      topic_root: Polianka.Session.Server.topic_folder(cwd),
      private_tmp: (is_map(sbx) && sbx[:private_tmp]) || nil
    })
  end
end
