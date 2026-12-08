defmodule Polianka.Upgrade.CodeChangeTest do
  @moduledoc """
  Every module in test/state_shapes.snapshot is a long-lived process whose state survives a hot reload.
  The snapshot gate forces a @vsn bump when a state struct changes. This test makes sure the bump comes
  with a working code_change: each module is handed the state of the previous version and must return
  `{:ok, state}` in the current shape. Removing a code_change clause (or its fallback) fails it.
  """
  use ExUnit.Case, async: true

  @snapshot Path.expand("../state_shapes.snapshot", __DIR__)

  # Modules that are not a process with a state of their own, or whose state is rebuilt on start.
  # Each needs a reason: a module that holds state across a reload belongs in the test below.
  @no_state %{
    Polianka.Egress.Conn => "connection process: owns a socket, restarted by the listener on upgrade",
    Polianka.Egress.Supervisor => "supervisor: no state to migrate, children keep their own",
    Polianka.Edge.TopicSup => "supervisor of one TopicEdge: no state of its own, the child keeps its own",
    Polianka.Edge.Node => "supervisor of the node's processes: no state of its own",
    Polianka.Topic.Cell => "supervisor: no state to migrate, children keep their own",
    Polianka.Egress.Policy => "plain struct held inside other states, not a process"
  }

  # Previous-state examples where the generic "same map with an older vsn" is not what the module reads.
  @old_state %{
    # no @vsn before: plain maps with the keys of the vsn 1 State structs
    Polianka.Config.Loader => %{files: [], stamps: nil, poll_ms: 60_000},
    Polianka.Worktrees.Dirty => %{running: %{}},
    Polianka.Compaction => %{o: [], task: nil},
    Polianka.Growth => %{o: [], task: nil},
    Polianka.Drill => %{o: [], task: nil},
    Polianka.Health.Sampler => %{opts: [], over: %{}},
    Polianka.Health.Alive => %{path: "/tmp/last_alive", every: 30_000},
    Polianka.GitLock => %{ops: %{}, mons: %{}, recovering: %{}},
    Polianka.EventStore.ReadPool => %{
      path: "/tmp/r.db",
      size: 1,
      max_queue: 1,
      free: [],
      busy: %{},
      queue: :queue.new(),
      qlen: 0,
      restarts: 0,
      backoff: 100,
      snap: nil
    },
    Polianka.Search => %{
      db: nil,
      path: "/tmp/s.db",
      store: nil,
      backfill: :done,
      task: nil,
      ttask: nil,
      transcript_ms: nil,
      subscribed: false,
      want_sub: false,
      want_backfill: false
    },
    Polianka.Worktrees.Repo => %{
      repo: "/tmp/r",
      main: nil,
      pool_dir: "/tmp/p",
      target: 0,
      cap: 0,
      poll_ms: 1,
      checkout_timeout: 1,
      workers: 1,
      sync_ms: 1,
      tip: nil,
      ready?: false,
      trees: nil,
      spares: %{},
      leases: %{},
      orphans: MapSet.new(),
      serial: {:queue.new(), :queue.new()},
      serial_running: nil,
      tasks: %{},
      waiters: %{},
      done: %{},
      done_order: :queue.new(),
      notify: %{},
      pending_spawns: [],
      sync: %{},
      converted: %{},
      seq: 0
    },
    Polianka.Janitor => [root: "/tmp/j", worktrees: nil, first_ms: 1],
    Polianka.Capture => %{deps: [], store: nil, settings: %{}, context: %{}, tasks: %{}, notify: nil},
    Polianka.Core.Indexes => %{store: nil, rebuild: false},
    Polianka.SlowLog => %{file: "/tmp/slow.log", size: 0, max: 1, keep: 1, hid: {Polianka.SlowLog, :x}, name: :x},
    # v2: a plain map with the keys of the v3 State struct (fenced_by only existed once fenced)
    Polianka.EventStore => %{
      vsn: 2,
      name: :s,
      path: "/tmp/x.db",
      dir: "/tmp",
      phase: :ready,
      pending: [],
      fenced: false,
      db: nil,
      stmts: %{},
      queue: [],
      qn: 0,
      flush: false,
      seqs: %{},
      mode: :ok,
      disk: :ok,
      seg: %{last: 0, task: nil, waiters: []},
      backup: nil,
      backup_day: nil,
      pool: nil
    },
    # v1: plain maps with the keys of the v2 State structs
    Polianka.Broker => %{
      dir: "/tmp/b",
      deliver: nil,
      grants: nil,
      roots: [],
      timeout_ms: 1,
      exec: nil,
      create_grant: nil,
      emit: nil,
      home: "/",
      recs: %{},
      tasks: %{},
      approving: %{}
    },
    # v2: struct without sup, queue and backoff (v3 added them)
    Polianka.ExportView => %{
      vsn: 2,
      dir: "/tmp/e",
      debounce: 1,
      rows: nil,
      timers: %{},
      running: %{},
      again: MapSet.new()
    },
    # v2: a plain map with the keys of the v3 State struct (scope and good_scope are set by the first probe)
    Polianka.Watches.Watch => %{w: %{}, hub: :h, cfg: %{}, first: false, last: nil, probe: nil, waiters: [], tref: nil},
    # v3: a plain map with the keys of the v4 State struct
    Polianka.Watches.Hub => %{
      cfg: nil,
      name: :h,
      store: nil,
      dsup: nil,
      armed: %{},
      guards: %{},
      wakes: %{},
      persisted: nil,
      wake_buf: %{},
      inflight: 0,
      slots: %{},
      hub_down: false,
      hub_up_at: 0,
      hub_was_live: false,
      last_tick: 0,
      lag_until: 0,
      lag_why: "",
      restarts: %{}
    },
    # v1: plain map with the keys of the v2 State struct
    Polianka.Topic.Writer => %{vsn: 1, topic: "t", owners: MapSet.new(), nowait: %{}},
    # v1: plain map with the keys of the v2 State struct
    Polianka.Persist.Db => %{db: nil, pending: %{}, timer: nil, tables: MapSet.new()},
    # v1: plain maps with the keys of the v2 State structs
    Polianka.Topic.Cell.Idle => %{topic: "t", cell: nil, last: nil, idle_ms: 0},
    Polianka.ReadTiming => %{file: "f", samples: %{}, flush_ms: 1000, hid: {Polianka.ReadTiming, :x}},
    # v1: a plain map; the oldest ones lacked prints, live, reconciled_at, env, msg_seen, msg_sent, resolve and jsid
    Polianka.Jobs => %{
      node: "s1",
      home: "h",
      tmp: "t",
      emit: &Polianka.Jobs.noop_emit/4,
      on_rows: nil,
      now: &Polianka.Jobs.now_ms/0,
      resync_ms: 1,
      tail_ms: 1,
      jobs: %{}
    },
    # v1: plain maps with the keys of the v2 State struct
    Polianka.EventStore.BlobMirror => %{
      vsn: 1,
      src: "s",
      dst: "d",
      every: 1000,
      done: MapSet.new(),
      task: nil,
      waiters: []
    },
    Polianka.EventStore.Watch => %{store: Polianka.EventStore, every: 5000, timeout: 3000, misses: 0, wedged: false},
    # v2: a plain map (v3 is the State struct); v1 lacked released and done
    Polianka.Commands.Queue => %{topic: "t", items: [], running: %{}, timer: nil, cell: false, released: %{}, done: %{}},
    # v1: a plain map with vsn, slots, leases and waiting (v2 is the State struct)
    Polianka.BuildSlots.Pool => %{
      vsn: 1,
      slots: %{1 => %{slot: 1, dir: "d", commit: nil, lease: nil}},
      leases: %{},
      waiting: []
    },
    # v2: the State struct without :writer, :lanes and :waiters (per-topic write lanes, added in v3); the bare
    # map of v1 takes the second code_change clause
    Polianka.Edge.SessionTable =>
      %Polianka.Edge.SessionTable.State{tab: :old_tab, vsn: 2} |> Map.drop([:writer, :lanes, :waiters]),
    Polianka.Root.DevRepo => %{repo: "/tmp/r", debounce: 1000, max_delay: 5000, pending: nil, timer: nil},
    # v2: the State struct without :rq and :relaunch_slots, held mon => pid (v1 was the same as a bare map)
    Polianka.Jcode.LaunchGate =>
      %Polianka.Jcode.LaunchGate.State{slots: 4, q: :queue.new(), vsn: 2, held: %{:mon => self()}}
      |> Map.drop([:rq, :relaunch_slots]),
    # no @vsn before: plain maps with the keys of the vsn 1 State structs
    # (Tables was nil, Latest.Index the bare file map)
    Polianka.BuildSlots.TestCache => %{},
    Polianka.Topic.Tables => nil,
    # vsn 0 (no @vsn): entries without token, joinable, claimed and watch
    Polianka.Machine.Daemon => %{
      qmax: 3,
      s: %{"s1" => %{state: :running, fails: 0, why: nil, release: nil, mon: nil}}
    },
    # vsn 1 held no fwd, refused or healed maps and its conns had no caps
    Polianka.TopicLink.Hub => %{store: Polianka.EventStore, conns: %{}, down: %{}, smokes: %{}},
    Polianka.Persist.Latest.Index => %{"/tmp/f" => {self(), self()}},
    PoliankaWeb.PageCache => %{vsn: nil, dirty: %{}},
    PoliankaWeb.PageWarmer => %{},
    PoliankaWeb.SessionLive.LiveText => %{watchers: %{}, subs: %{}, buf: %{}, timer: nil},
    Polianka.Edge.Runtime.JobsFeed => %{sid: "s1", jobs: nil},
    Polianka.Edge.Tick.Server => %{target: nil, msg: :tick, ms: 1000},
    Polianka.Edge.Node.Env => %{vsn: 1, inst: :old_node, db: nil, tab: nil},
    Polianka.Edge.Node.Tick => %{vsn: 2, inst: :old_node, st: %{vsn: 2, o: [], topic: "t", tasks: %{}}},
    Polianka.Jcode.Conn => %{vsn: 2, sock: nil, owner: nil, buf: "", next_id: 1, frames: 0, paused: true},
    Polianka.EdgeLink.Client => %{
      vsn: 1,
      o: %{},
      db: nil,
      sock: nil,
      buf: "",
      up: false,
      acked: 0,
      sent: 0,
      pending: %{},
      down_since: 0
    },
    Polianka.Session.Budget => %{
      vsn: 2,
      id: "s1",
      fails: [1],
      gen: 1,
      roles: MapSet.new([:server]),
      counted: 0,
      mons: %{},
      now: &System.monotonic_time/0
    },
    Polianka.Root.Server => %{vsn: 1, o: [], obl: %{}},
    # v1: no grants, denied, deny_window (v3 is the State struct, v2 a plain map)
    Polianka.Egress.Listener => %{vsn: 1, cfg: %{policy: %Polianka.Egress.Policy{}}},
    # v3: the State struct without :grant_cache (the welcome's grant fold cache, added in v4); the v1 bare map
    # takes the second code_change clause, the same struct/2 fill
    Polianka.EdgeLink.Core =>
      %Polianka.EdgeLink.Core.State{vsn: 3, store: Polianka.EventStore, blob_opts: nil} |> Map.delete(:grant_cache),
    # v2: a plain map with the keys of the v3 State struct (the bare map is the v1 shape)
    Polianka.Actions.Server => %{
      deps: %{},
      repo: "r",
      file: "f",
      dev_dir: "d",
      runs: [],
      queued: [],
      cards: %{},
      grant_uses: %{},
      keys: [],
      live: %{},
      tasks: %{},
      held: false
    },
    Polianka.Session.Server => %Polianka.Session.Server.Data{id: "s1", vsn: 6},
    # v2: no :tools (the reply cache and parked io of agent tool calls, added in v3)
    # v3: the projection a plain map of tables on the heap, a per-topic rows cache (v4 moved both into Topic.Tables)
    # v3: projection tables on the heap; v4: plain map with the keys of the v5 State struct (audit_* only after an audit)
    # vsn 1: no state at all (nil), no heir
    Polianka.Topic.Tables => nil,
    Polianka.Topic.Server => %{vsn: 3, topic: "t_cc_old", seq: 0, proj: %{tables: %{}, aux: %{}, errors: []}},
    # v1: the bare serializer %{topic, io, server}; v2 holds the topic-scoped State as a plain keys-map, v3 as a struct
    Polianka.Edge.TopicEdge => %{vsn: 2, o: [], topic: "t", io: %{}, server: nil, tasks: %{}}
  }

  @shapes (for line <- File.read!(@snapshot) |> String.split("\n", trim: true),
               not String.starts_with?(line, "#"),
               [mod, "vsn=" <> vsn, "fields=" <> fields] <- [String.split(line, " ", parts: 3)] do
             {Module.concat([mod]), String.to_integer(vsn), if(fields == "-", do: [], else: String.split(fields, ","))}
           end)

  @external_resource @snapshot

  test "the snapshot lists the process modules" do
    assert length(@shapes) >= 20
  end

  for {mod, vsn, fields} <- @shapes do
    @mod mod
    @vsn_now vsn
    @fields fields
    test "#{inspect(mod)} migrates the state of the previous version" do
      check(@mod, @vsn_now, @fields)
    end
  end

  defp check(mod, vsn_now, fields) do
    Code.ensure_loaded!(mod)

    case Map.fetch(@no_state, mod) do
      {:ok, reason} ->
        assert is_binary(reason)

      :error ->
        old_vsn = max(vsn_now - 1, 0)
        old = Map.get_lazy(@old_state, mod, fn -> %{vsn: old_vsn} end)

        result =
          cond do
            function_exported?(mod, :code_change, 3) -> apply(mod, :code_change, [old_vsn, old, []])
            function_exported?(mod, :code_change, 4) -> apply(mod, :code_change, [old_vsn, :sys_state, old, []])
            true -> flunk("#{inspect(mod)} holds state (snapshot vsn=#{vsn_now}) but defines no code_change/3 or /4")
          end

        assert {:ok, new} = elem_state(result), "#{inspect(mod)}.code_change returned #{inspect(result)}"
        assert is_map(new)
        if mod == Polianka.Topic.Server, do: assert(%{replies: %{}, parked: %{}} = new.tools)

        if fields != [] do
          # a struct state: every key of the current struct exists after the migration
          keys = new |> Map.delete(:__struct__) |> Map.keys() |> Enum.map(&Atom.to_string/1)
          missing = fields -- keys
          assert missing == [], "#{inspect(mod)} state lacks #{inspect(missing)} after code_change"
        end
    end
  end

  # code_change/4 (sys state) returns {:ok, sys_state, data}; code_change/3 returns {:ok, state}.
  defp elem_state({:ok, _sys, data}), do: {:ok, data}
  defp elem_state(other), do: other
end
