defmodule Polianka.HotLoad.StateShapeTest do
  @moduledoc """
  R6: a long-lived process must not keep a local (anonymous) fun in its state. A local fun
  points at the module version that created it; after two hot loads that code is purged and
  calling the fun raises `:badfun`. External captures (`&Mod.fun/arity`) and `{m, f, a}`
  resolve by name at call time and survive.

  For every GenServer / gen_statem in lib/ this either builds the init state from typical
  opts (calling `init/1` in a throwaway process) and asserts no local fun is reachable in it,
  or lists the module as an exception with the reason (see docs/hot-load-audit.md).
  """
  use ExUnit.Case, async: false

  @lib Path.expand("../../lib", __DIR__)

  # module => why init/1 is not run here (it opens sockets, named tables, sqlite files or
  # needs a live supervision tree); each was audited by reading init/1 and its callers
  @exceptions %{
    Polianka.Core.Indexes => "owns two ETS tables; state is the table refs (atoms)",
    Polianka.Topic.Tables.Heir =>
      "stateless ETS heir for the topic tables; state is nil, owns nothing until a owner dies",
    Polianka.Topic.Tables =>
      "owns the meta ETS and one table per topic; state is %{heir: monitor ref | nil} (vsn 2, nil before)",
    Polianka.ReadTiming => "attaches telemetry, writes <data_dir>/parity; state is a path, sample lists and ints",
    Polianka.Janitor => "daily sweep of var/; state is its option list",
    Polianka.Worktrees.Snapshot =>
      "owns the named ETS table :polianka_worktree_snapshot; state is a State struct of running reads and current read refs, no funs",
    Polianka.Worktrees.Prune =>
      "periodic prune of polianka worktrees; state is %{root: path | nil, last: summary | nil}",
    Polianka.Worktrees.ScopeMemory =>
      "owns the named ETS table :polianka_worktree_scope_memory; state is nil, no funs; rows are {sid, scope, at} tuples",
    Polianka.Drill => "weekly restore drill; state is options and a task {pid, ref}",
    Polianka.Growth => "6-hourly size sampling; state is options and a task struct",
    Polianka.Compaction =>
      "periodic compaction tick; state is options and a task struct, started by start_child on deploy",
    Polianka.Topic.Cell.Idle => "idle watcher; state is a small map of counters, read-only",
    Polianka.Health.Sampler => "read-only sampler; state is an options keyword list and a map of names to ms",
    Polianka.Health.Alive => "writes <data_dir>/last_alive; state is a path and an interval",
    Polianka.Edge.Node.Env =>
      "opens runtime.db and the mirror ETS; state is the db handle, :o (atoms/MFA), root and the table name (audited)",
    Polianka.Edge.Node.Tick =>
      "30 s ticker; state is the instance name and a base Runtime.State without funs (audited)",
    Polianka.Session.Server => "gen_statem with ports/budget registry; Data holds no funs (audited)",
    Polianka.Worktrees.Repo => "runs git; queued serial jobs are closures (documented exception, short-lived)",
    Polianka.Worktrees.Dirty => "named ETS table; state is running refs, a path queue and failure counters, no funs",
    Polianka.Jcode.Conn => "registers with Session.Budget; state is sock/buf/ints",
    Polianka.Jcode.LaunchGate =>
      "launch-slot semaphore; state is counts, pids, kinds, monitor refs and two queues of {ref, from}, no funs",
    Polianka.Edge.Runtime.JobsFeed => "starts Polianka.Jobs; passes &HostDeps.emit/4 (external)",
    Polianka.Search => "opens search.db and subscribes; state holds no funs",
    PoliankaWeb.Presence => "web tree; default ping is a local capture: see var/hlsafe-glue.diff",
    PoliankaWeb.SessionLive.LiveText => "named ETS table; state holds no funs",
    Polianka.GitLock => "registered singleton name; state maps only",
    Polianka.Machine.Pages.Readers =>
      "owns the named ETS table :polianka_machine_pages (homed topics, nid -> topic, live rows; no db conn kept); state is plain data, no funs",
    Polianka.Records.Monitors.Server =>
      "owns the named ETS tables :polianka_records_monitors and the monitors log; state is opts, memo, history and slow summary maps; :stores may be a test fun, production passes none",
    PoliankaWeb.PageCache => "named ETS table @cache and a PubSub subscription; state is vsn and dirty maps only",
    PoliankaWeb.PageWarmer => "warm-up work runs in Task.Supervisor children; state holds only the overview task pid",
    Polianka.Blobs.Derive.Warm =>
      "blob derivative warm-up queue; state is a queue of {sha, mime, store}, the backfill cursor, store name, pace and a test-only :run fun (nil in production); ffmpeg work runs in Polianka.Tasks children (audited)",
    Polianka.EdgeLink.Client => "opens edge sqlite and connects; :command_handler is &Runtime.handle/1 (external)",
    Polianka.EdgeLink.Core => "opens the blob mirror on the event store",
    Polianka.Egress.Listener => "listens on a unix socket; default on_event is external (asserted below)",
    Polianka.TopicNode.CliSocket =>
      "topic node cli.sock listener; state is ids, paths, holder map, listen socket and acceptor pid, plus a :stop fun (&System.stop/1 or a test closure); only in a topic node tree, whose release is pinned for its life",
    Polianka.TopicNode.Holders =>
      "topic node holder check and release pin; state is the topic id, timer settings, an empty-check counter and the flock port, no funs; only in a topic node tree whose release is pinned for its life",
    Polianka.TopicNode.Link =>
      "topic node hub link; state keeps its start options (apply_fun/status_fun/append_fun closures, a transport module); only in a topic node tree whose release is pinned for its life, so a hot load never reaches it",
    Polianka.TopicLink.Hub =>
      "hub end of the topic link; state is the store name and maps of connections (pid, monitor ref, home, epoch, last status), no funs; only started when topic_link_enabled is on, which a restart applies",
    Polianka.TopicLink.Transcribe =>
      "hub transcript projection of replicated node events; state is an empty map, no funs; started lazily under the core supervisor, so a hot load starts it on first use",
    Polianka.EventStore => "owns core.db; state holds no funs",
    Polianka.Persist.Latest.Index => "named registry of writer pids; state is %{file => {writer, owner}}, pids only",
    Polianka.Persist.Db =>
      "owns edge_state.db; state is the sqlite handle, a pending map of binaries, a timer ref and table names, no funs",
    Polianka.EventStore.ReadPool => "spawns sqlite reader processes",
    Worker => "Polianka.EventStore.ReadPool.Worker (nested defmodule Worker): sqlite reader, no funs",
    Polianka.BuildSlots.TestCache => "opens a named dets table",
    Polianka.SlowLog => "attaches telemetry with &handle_event/4 (external); persistent_term ctx has no funs",
    Polianka.Topic.Server => "needs the topic registry/store; state audited: only data and refs",
    Polianka.Commands.Queue =>
      "per-topic command queue; items hold the send closure of one attempt (seconds), a badfun needs two loads while an attempt runs, the topic server resubmits open commands on restart",
    Polianka.Edge.Tick.Server => "holds only target pid, message and interval; ticks are plain sends",
    Polianka.Edge.TopicEdge =>
      "per-topic state (Runtime.State scoped to the topic): pids, maps, io task refs and held inputs as data; funs only live in Polianka.Tasks children (audited, needs the node tree)",
    Polianka.Edge.SessionTable =>
      "owns the :edge_sessions ETS table and an optional db handle; state is flags, ids, write-lane pids and refs and waiting callers; :writer is a test-only fun, nil in production",
    Polianka.Topic.Writer =>
      "per-topic batching appender; state is topic, a set of session ids, queued write calls ({from, ...} data) and refs, no funs",
    Polianka.Capture =>
      "subscribes to the event store; prod passes no :deps (test fakes only), state holds data and task refs",
    Polianka.Records.Runner =>
      "records reconciler runner; needs a store and PubSub; state is the store ref, reconciler module, queues, maps of keys to seqs/pids/counts; :hint_filter is a test-only fun, nil in production; the reconciler :state is the lane's data (no funs by contract)"
  }

  defp local_funs(term, path \\ [])

  defp local_funs(f, path) when is_function(f) do
    if Function.info(f, :type) == {:type, :external}, do: [], else: [{Enum.reverse(path), f}]
  end

  defp local_funs(%{} = m, path),
    do: Enum.flat_map(Map.to_list(m), fn {k, v} -> local_funs(k, path) ++ local_funs(v, [k | path]) end)

  defp local_funs(l, path) when is_list(l),
    do: l |> Enum.with_index() |> Enum.flat_map(fn {v, i} -> local_funs(v, [i | path]) end)

  defp local_funs(t, path) when is_tuple(t), do: local_funs(Tuple.to_list(t), path)
  defp local_funs(_, _), do: []

  # run init/1 in a throwaway process (it may trap exits, send itself messages, start timers)
  defp init_state(mod, arg) do
    task =
      Task.async(fn ->
        r = mod.init(arg)

        st =
          case r do
            {:ok, st} -> st
            {:ok, st, _} -> st
            other -> flunk("#{inspect(mod)}.init returned #{inspect(other)}")
          end

        st
      end)

    Task.await(task, 10_000)
  end

  defp tmp(name) do
    d = Path.join(System.tmp_dir!(), "hl_state_#{name}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(d)
    on_exit(fn -> File.rm_rf(d) end)
    d
  end

  defp assert_no_local_funs(mod, st) do
    assert local_funs(st) == [], "#{inspect(mod)} keeps local funs in state: #{inspect(local_funs(st))}"
  end

  test "typical init states hold no local funs" do
    cases = [
      {Polianka.Broker, [data_dir: tmp("broker")]},
      {Polianka.Broker, Polianka.Broker.Glue.broker_opts(data_dir: tmp("broker2"))},
      {Polianka.Session.Budget, [id: "s1"]},
      {Polianka.ExportView, [dir: tmp("export"), subscribe: false]},
      {Polianka.BuildSlots.Pool, [root: tmp("slots"), k: 2]},
      {Polianka.EventStore.Watch, []},
      {Polianka.Config.Loader, [files: [], poll_ms: 60_000]},
      {Polianka.EventStore.BlobMirror, [src: tmp("bsrc"), dst: tmp("bdst")]},
      {Polianka.Root.DevRepo, {tmp("devrepo"), []}},
      {Polianka.Jobs, [node: "n1", jcode_home: tmp("jhome"), tmpdir: tmp("jtmp")]},
      {Polianka.Actions.Server, [repo: tmp("actions")]},
      {Polianka.Root.Server, [dir: tmp("root"), topic: "hl-state-#{System.unique_integer([:positive])}"]},
      {Polianka.Watches.Watch, [w: %{}, hub: self(), cfg: %{now: &Polianka.Watches.now_ms/0}, first_check: true]},
      {Polianka.Watches.Hub, [cfg: %{tick_ms: 60_000, now: &Polianka.Watches.now_ms/0}, dsup: self()]},
      {Polianka.Machine.Daemon, [qmax: 2]},
      {Polianka.Records.Link, [store: Polianka.EventStore, topic: "hl-state", every_ms: 60_000]},
      {Polianka.Core.CoreWatch, [core: Polianka.EdgeLink.Core]}
    ]

    for {mod, arg} <- cases, do: assert_no_local_funs(mod, init_state(mod, arg))
  end

  test "default callbacks are external captures" do
    for f <- [
          &Polianka.Egress.Listener.ignore_event/1,
          &Polianka.Jobs.noop_emit/4,
          &Polianka.Jobs.now_ms/0,
          &Polianka.Broker.ok2/2,
          &Polianka.Broker.none1/1,
          &Polianka.Session.Budget.now/0,
          &Polianka.ExportView.topic_rows/2
        ],
        do: assert(Function.info(f, :type) == {:type, :external})
  end

  test "struct state code_change fills fields added since the old code" do
    old = Map.delete(struct(Polianka.Root.Server.State), :export_t)
    assert {:ok, %Polianka.Root.Server.State{export_t: nil}} = Polianka.Root.Server.code_change(2, old, [])
  end

  # known pre-existing failure: PageCache and PageWarmer lack an audit row (fails alone)
  test "every long-lived process in lib/ is checked or a documented exception" do
    checked =
      MapSet.new([
        Polianka.Broker,
        Polianka.Session.Budget,
        Polianka.ExportView,
        Polianka.BuildSlots.Pool,
        Polianka.EventStore.Watch,
        Polianka.EventStore.BlobMirror,
        Polianka.Root.DevRepo,
        Polianka.Jobs,
        Polianka.Actions.Server,
        Polianka.Root.Server,
        Polianka.Watches.Watch,
        Polianka.Watches.Hub,
        Polianka.Config.Loader,
        Polianka.Machine.Daemon,
        Polianka.Records.Link,
        Polianka.Core.CoreWatch
      ])

    found =
      for f <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          src = File.read!(f),
          [_, mod] <-
            Regex.scan(~r/defmodule\s+([\w.]+)\s+do(?:(?!defmodule).)*?(?:use GenServer|@behaviour :gen_statem)/s, src),
          do: Module.concat([mod])

    missing = Enum.reject(found, &(&1 in checked or Map.has_key?(@exceptions, &1)))
    assert found != []
    stale = Map.keys(@exceptions) -- found
    assert stale == [], "exceptions for modules that are not processes: #{inspect(stale)}"

    assert missing == [],
           "unaudited processes: #{inspect(missing)} (add a case or an exception + docs/hot-load-audit.md row)"
  end
end
