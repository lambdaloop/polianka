defmodule Polianka.JobsTest do
  use ExUnit.Case, async: true
  alias Polianka.Jobs
  alias Polianka.Jobs.{Core, Sources}

  test "swarm status map" do
    assert Core.swarm_status("completed") == "done"
    assert Core.swarm_status("crashed") == "failed"
    assert Core.swarm_status("killed") == "cancelled"
    assert Core.swarm_status("running") == "running"
    assert Core.swarm_status(nil) == "running"
    # jcode's idle lifecycle states are alive but not in a turn: never "running"
    for x <- ~w(ready spawned queued blocked pending todo READY), do: assert(Core.swarm_status(x) == "idle", x)
  end

  test "sessions: a ready member is idle, running only while in a turn, done when finished" do
    s = fn st -> [%{"session_id" => "a", "swarm_status" => st, "agent_label" => "a"}] end
    loaded = MapSet.new(["a"])
    st = Core.on_sessions(Core.new(), "o", s.("running"), loaded, 0)
    assert st.rows["a"]["status"] == "running"
    st = Core.on_sessions(st, "o", s.("ready"), loaded, 1)
    assert st.rows["a"]["status"] == "idle"
    st = Core.on_sessions(st, "o", s.("running"), loaded, 2)
    assert st.rows["a"]["status"] == "running"
    st = Core.on_sessions(st, "o", s.("ready"), loaded, 3)
    assert st.rows["a"]["status"] == "idle"
    # an idle member that jcode no longer lists or has unloaded retires too
    gone = Core.on_sessions(st, "o", [], loaded, 4)
    assert %{"status" => "cancelled", "reason" => "no longer listed by jcode"} = gone.rows["a"]
    unl = Core.on_sessions(st, "o", s.("ready"), MapSet.new([]), 4)
    assert %{"status" => "cancelled", "reason" => "no longer loaded by jcode"} = unl.rows["a"]
    done = Core.on_sessions(st, "o", s.("completed"), loaded, 4)
    assert done.rows["a"]["status"] == "done"
  end

  test "dead unseen members are not rows; detached bg checks pid, attached checks owner_pid" do
    s = %{"session_id" => "z", "swarm_status" => "running"}
    assert Core.on_sessions(Core.new(), "o", [s], MapSet.new([]), 0).rows == %{}
    alive = fn p -> p == 7 end
    f = fn m -> Map.merge(%{"task_id" => "t1", "status" => "running"}, m) end
    st = Core.on_bg_files(Core.new(), "o", [f.(%{"pid" => 1, "owner_pid" => 7})], alive, 0)
    assert st.rows["t1"]["status"] == "running"
    st = Core.on_bg_files(Core.new(), "o", [f.(%{"pid" => 1, "owner_pid" => 7, "detached" => true})], alive, 0)
    assert st.rows["t1"]["status"] == "failed"
  end

  test "put keeps started_at and does not revive terminal rows" do
    st = Core.put(Core.new(), %{"id" => "a", "status" => "running"}, 1)
    st = Core.put(st, %{"id" => "a", "status" => "done"}, 5)
    assert %{"started_at" => 1, "ended_at" => 5, "status" => "done"} = st.rows["a"]
    assert Core.put(st, %{"id" => "a", "status" => "running"}, 6).rows["a"]["status"] == "done"
    assert Core.put(st, %{"id" => "a", "status" => "running"}, 6, revive: true).rows["a"]["status"] == "running"
  end

  test "sessions: unlisted and unloaded members retire" do
    s = fn id, st -> %{"session_id" => id, "swarm_status" => st, "agent_label" => id} end
    st = Core.on_sessions(Core.new(), "o", [s.("a", "running"), s.("b", "running")], MapSet.new(["a", "b"]), 0)
    st = Core.on_sessions(st, "o", [s.("a", "running")], MapSet.new([]), 1)
    assert st.rows["a"]["reason"] == "no longer loaded by jcode"
    assert st.rows["b"]["reason"] == "no longer listed by jcode"
  end

  test "bg files: dead pid fails, stale finished skipped, unseen retire after grace" do
    alive = fn p -> p == 1 end

    files = [
      %{"task_id" => "t1", "status" => "running", "pid" => 1},
      %{"task_id" => "t2", "status" => "running", "pid" => 2},
      %{"task_id" => "t3", "status" => "completed", "completed_at" => 0},
      %{"task_id" => "../x", "status" => "running"}
    ]

    now = 20 * 60_000
    st = Core.on_bg_files(Core.new(), "o", files, alive, now)
    assert st.rows["t1"]["status"] == "running"
    assert st.rows["t2"]["reason"] == "lost: its process is gone"
    refute st.rows["t3"]
    refute st.rows["../x"]
    st = Core.on_bg_files(st, "o", [], alive, now + 1)
    assert st.rows["t1"]["reason"] == "no longer reported by jcode"
  end

  test "progress-only rows get a grace period" do
    st = Core.on_progress(Core.new(), %{"task_id" => "p", "label" => "build"}, 0)
    assert Core.on_bg_files(st, "o", [], fn _ -> true end, 1000).rows["p"]["status"] == "running"
    assert Core.on_bg_files(st, "o", [], fn _ -> true end, 61_000).rows["p"]["status"] == "cancelled"
  end

  test "diff: hard changes always, soft rate limited" do
    row = Core.host_row("n", %{"id" => "a", "status" => "running", "last_line" => "1"})
    {[_], p} = Core.diff([row], %{}, 0)
    {[], p} = Core.diff([%{row | "last_line" => "2"}], p, 1000)
    {[_], p} = Core.diff([%{row | "status" => "done"}], p, 1000)
    {[_], _} = Core.diff([%{row | "status" => "done", "last_line" => "3"}], p, 20_000)
  end

  @tag :tmp_dir
  test "sources and the tracker", %{tmp_dir: d} do
    bg = Path.join(d, "jcode-bg-tasks")
    File.mkdir_p!(bg)

    File.write!(
      Path.join(bg, "t1.status.json"),
      JSON.encode!(%{
        task_id: "t1",
        status: "running",
        pid: String.to_integer(System.pid()),
        session_id: "n",
        display_name: "train"
      })
    )

    File.write!(Path.join(bg, "t9.status.json"), JSON.encode!(%{task_id: "t9", status: "running", session_id: "other"}))
    File.write!(Path.join(bg, "t1.output"), "a\nepoch 3\n\n")
    File.mkdir_p!(Path.join([d, "home", "state", "swarm"]))

    File.write!(
      Path.join([d, "home", "state", "swarm", "s.json"]),
      JSON.encode!(%{
        updated_at_unix_ms: 1,
        members: [%{session_id: "c1", report_back_to_session_id: "n", task_label: "child", status: "running"}]
      })
    )

    File.mkdir_p!(Path.join([d, "home", "active_pids"]))
    File.write!(Path.join([d, "home", "active_pids", "c1"]), System.pid())

    assert {:ok, [%{"task_id" => "t1"}]} = Sources.bg_status_files(d, "n")
    assert Sources.tail_line(d, "t1") == "epoch 3"
    assert MapSet.member?(Sources.loaded_sessions(Path.join(d, "home"), &Sources.pid_alive?/1), "c1")
    # the default check wants a process of this jcode home; the test BEAM is not one, so: unknown
    assert Sources.loaded_sessions(Path.join(d, "home")) == nil
    # a pid of another user (environ unreadable: pid 1 when not root) is not this home's jcode either
    File.write!(Path.join([d, "home", "active_pids", "c1"]), "1")

    if match?({:error, :eacces}, File.read("/proc/1/environ")),
      do: assert(Sources.loaded_sessions(Path.join(d, "home")) == nil)

    File.write!(Path.join([d, "home", "active_pids", "c1"]), System.pid())

    me = self()

    pid =
      start_supervised!(
        {Jobs,
         node: "n",
         jcode_home: Path.join(d, "home"),
         tmpdir: d,
         env: %{},
         tail_ms: 10,
         emit: fn t, n, r, _ -> send(me, {t, n, r}) end}
      )

    rows = Jobs.resync(pid)
    assert Enum.map(rows, & &1["id"]) |> Enum.sort() == ["c1", "t1"]
    assert_receive {"subagent.updated", "n", %{"id" => "bg:t1", "kind" => "task", "name" => "train"}}
    assert_receive {"subagent.updated", "n", %{"id" => "swarm:c1", "kind" => "agent"}}
    assert_receive {"subagent.reconcile", "n", %{"live" => ["bg:t1", "swarm:c1"]}}
    Polianka.TestWait.until(fn -> Enum.find(Jobs.rows(pid), &(&1["id"] == "t1"))["last_line"] == "epoch 3" end)
  end

  @tag :tmp_dir
  test "subagent.reconcile follows status transitions and repeats every 5 min", %{tmp_dir: d} do
    bg = Path.join(d, "jcode-bg-tasks")
    File.mkdir_p!(bg)

    st = fn status ->
      File.write!(
        Path.join(bg, "t1.status.json"),
        JSON.encode!(%{
          task_id: "t1",
          status: status,
          pid: String.to_integer(System.pid()),
          session_id: "n",
          completed_at: nil
        })
      )
    end

    st.("running")
    {:ok, clk} = Agent.start_link(fn -> 1_000_000_000_000 end)
    me = self()

    pid =
      start_supervised!(
        {Jobs,
         node: "n",
         jcode_home: Path.join(d, "home"),
         tmpdir: d,
         env: %{},
         tail_ms: 60_000,
         resync_ms: 3_600_000,
         now: fn -> Agent.get(clk, & &1) end,
         emit: fn t, n, r, _ -> send(me, {t, n, r}) end}
      )

    Jobs.resync(pid)

    assert_receive {"subagent.reconcile", "n",
                    %{"node" => "n", "live" => ["bg:t1"], "reason" => "no longer running in jcode", "at" => t0}}

    Jobs.resync(pid)
    refute_receive {"subagent.reconcile", _, _}, 50
    st.("completed")
    Jobs.resync(pid)
    assert_receive {"subagent.updated", "n", %{"id" => "bg:t1", "status" => "done"}}
    assert_receive {"subagent.reconcile", "n", %{"live" => []}}
    Agent.update(clk, &(&1 + 301_000))
    Jobs.resync(pid)
    assert_receive {"subagent.reconcile", "n", %{"live" => [], "at" => t1}}
    assert t1 - t0 >= 300_000
  end

  @tag :tmp_dir
  test "tracker: a ready swarm member is published idle and stays in the live set", %{tmp_dir: d} do
    snap = Path.join([d, "home", "state", "swarm", "s.json"])
    File.mkdir_p!(Path.dirname(snap))
    File.mkdir_p!(Path.join([d, "home", "active_pids"]))
    # a loaded session's pid must be a live process whose environment names this home (Sources.home_pid_alive?)
    port =
      Port.open(
        {:spawn_executable, System.find_executable("sleep")},
        [:binary, args: ["600"], env: [{~c"JCODE_HOME", String.to_charlist(Path.join(d, "home"))}]]
      )

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", [to_string(os_pid)], stderr_to_stdout: true, env: []) end)
    File.write!(Path.join([d, "home", "active_pids", "c1"]), to_string(os_pid))

    put = fn st ->
      File.write!(
        snap,
        JSON.encode!(%{
          updated_at_unix_ms: 1,
          members: [%{session_id: "c1", report_back_to_session_id: "n", task_label: "child", status: st}]
        })
      )
    end

    me = self()

    pid =
      start_supervised!(
        {Jobs,
         node: "n",
         jcode_home: Path.join(d, "home"),
         tmpdir: d,
         env: %{},
         tail_ms: 60_000,
         resync_ms: 3_600_000,
         emit: fn t, n, r, _ -> send(me, {t, n, r}) end}
      )

    put.("running")
    Jobs.resync(pid)
    assert_receive {"subagent.updated", "n", %{"id" => "swarm:c1", "status" => "running"}}
    assert_receive {"subagent.reconcile", "n", %{"live" => ["swarm:c1"]}}
    put.("ready")
    Jobs.resync(pid)
    assert_receive {"subagent.updated", "n", %{"id" => "swarm:c1", "status" => "idle"}}
    refute_receive {"subagent.reconcile", _, %{"live" => []}}, 50
    put.("completed")
    Jobs.resync(pid)
    assert_receive {"subagent.updated", "n", %{"id" => "swarm:c1", "status" => "done"}}
    assert_receive {"subagent.reconcile", "n", %{"live" => []}}
  end

  @doc false
  def paths(home, tmp),
    do: %{home: home, tmp: tmp, jsid: "session_eagle_1", env: %{"JCODE_STATE_DIR" => Path.join(home, "state")}}

  @tag :tmp_dir
  test "an Elixir-hosted session's swarm members and bg tasks: jcode ids, its own home and private tmp", %{tmp_dir: d} do
    # the hub node id differs from the jcode session id the members report back to; the daemon is
    # sandboxed, so active_pids holds pids of another pid namespace
    home = Path.join(d, "sess/home")
    tmp = Path.join(d, "run/tmp")
    File.mkdir_p!(Path.join([home, "state", "swarm"]))

    File.write!(
      Path.join([home, "state", "swarm", "session_session_eagle_1.json"]),
      JSON.encode!(%{
        updated_at_unix_ms: 5,
        members: [
          %{session_id: "session_eagle_1", status: "running"},
          %{
            session_id: "session_kangaroo_2",
            report_back_to_session_id: "session_eagle_1",
            friendly_name: "kangaroo",
            status: "running"
          },
          %{
            session_id: "session_poodle_3",
            report_back_to_session_id: "session_eagle_1",
            friendly_name: "poodle",
            status: "ready"
          }
        ]
      })
    )

    File.mkdir_p!(Path.join(home, "active_pids"))
    File.write!(Path.join([home, "active_pids", "session_kangaroo_2"]), "143")
    File.mkdir_p!(Path.join(tmp, "jcode-bg-tasks"))

    File.write!(
      Path.join([tmp, "jcode-bg-tasks", "b1.status.json"]),
      JSON.encode!(%{
        task_id: "b1",
        status: "running",
        pid: String.to_integer(System.pid()),
        session_id: "session_eagle_1",
        display_name: "mix test"
      })
    )

    me = self()
    # started with nothing but the hub node id, like JobsFeed; paths come from the resolver
    pid =
      start_supervised!(
        {Jobs,
         node: "s_01HUB",
         env: %{},
         tail_ms: 60_000,
         resync_ms: 3_600_000,
         resolve: {__MODULE__, :paths, [home, tmp]},
         emit: fn t, n, r, _ -> send(me, {t, n, r}) end}
      )

    rows = Jobs.resync(pid)
    by = Map.new(rows, &{&1["id"], &1})
    assert by["session_kangaroo_2"]["status"] == "running"
    assert by["session_kangaroo_2"]["name"] == "kangaroo"
    assert by["session_poodle_3"]["status"] == "idle"
    assert by["b1"]["status"] == "running"
    refute Map.has_key?(by, "session_eagle_1")

    assert_receive {"subagent.updated", "s_01HUB",
                    %{"id" => "swarm:session_kangaroo_2", "kind" => "agent", "status" => "running"}}
  end

  @doc false
  def got_rows(pid, rows), do: send(pid, {:on_rows, length(rows)})

  test "on_rows can be an MFA, and a tracker from before resolve existed learns it from its feed" do
    home = Path.join(System.tmp_dir!(), "jobs-legacy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(home, "jcode-bg-tasks"))

    File.write!(
      Path.join([home, "jcode-bg-tasks", "b9.status.json"]),
      JSON.encode!(%{
        task_id: "b9",
        status: "running",
        pid: String.to_integer(System.pid()),
        session_id: "s_LEG",
        display_name: "x"
      })
    )

    pid =
      start_supervised!(
        {Jobs,
         node: "s_LEG",
         env: %{},
         jcode_home: home,
         tmpdir: home,
         tail_ms: 60_000,
         resync_ms: 3_600_000,
         on_rows: {__MODULE__, :got_rows, [self()]}}
      )

    Jobs.resync(pid)
    assert_receive {:on_rows, n} when n >= 1
    # old state shape: no :resolve key (code_change marks it :learn); the feed for the node is not up yet, then it is
    :ok = :sys.suspend(pid)
    :sys.replace_state(pid, &(&1 |> Map.from_struct() |> Map.delete(:resolve)))
    :ok = :sys.change_code(pid, Jobs, 1, [])
    :ok = :sys.resume(pid)
    Jobs.resync(pid)
    assert :sys.get_state(pid).resolve == :learn
    {:ok, _} = Registry.register(Polianka.Registry, {:jobs_feed, "s_LEG"}, nil)
    Jobs.resync(pid)
    assert {Polianka.Edge.Runtime.JobsFeed, :paths, [Polianka.Session.Server, "s_LEG"]} = :sys.get_state(pid).resolve
  end

  test "bg task pids are not judged when the session pid namespace is not visible on the host" do
    # unknown namespace (loaded_sessions nil): a recorded pid that is not on the host must not read as lost
    assert Sources.bg_pid_alive(nil).(4_000_000)
    refute Sources.bg_pid_alive(MapSet.new()).(4_000_000)
    assert Sources.bg_pid_alive(MapSet.new()).(String.to_integer(System.pid()))
  end

  @tag :tmp_dir
  test "B218: members of an older swarm snapshot are still listed", %{tmp_dir: d} do
    dir = Path.join([d, "home", "state", "swarm"])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "old.json"),
      JSON.encode!(%{
        updated_at_unix_ms: 1,
        members: [%{session_id: "a1", status: "running"}, %{session_id: "shared", status: "running"}]
      })
    )

    File.write!(
      Path.join(dir, "new.json"),
      JSON.encode!(%{updated_at_unix_ms: 2, members: [%{session_id: "shared", status: "completed"}]})
    )

    ms = Sources.swarm_members(Path.join(d, "home"), %{})
    assert Enum.sort(Enum.map(ms, & &1["session_id"])) == ["a1", "shared"]
    assert Enum.find(ms, &(&1["session_id"] == "shared"))["status"] == "completed"
  end
end
