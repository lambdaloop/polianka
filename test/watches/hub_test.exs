defmodule Polianka.Watches.HubTest do
  use ExUnit.Case, async: true
  alias Polianka.Watches
  alias Polianka.Watches.Runner

  defp r(out, exit \\ 0), do: %{exit: exit, stdout: out, stderr: "", ms: 1, error: false}

  defp clock(t0 \\ 1_000_000_000) do
    {:ok, a} = Agent.start_link(fn -> t0 end)
    {fn -> Agent.get(a, & &1) end, fn d -> Agent.update(a, &(&1 + d)) end}
  end

  defp start(cfg) do
    name = :"hub_#{System.unique_integer([:positive])}"
    me = self()

    base = %{
      emit: fn t, n, p, tk -> send(me, {:emit, t, n, p, tk}) end,
      wake: fn o, text, d, mode ->
        send(me, {:wake, o, text, d, mode})
        :delivered
      end,
      batch_ms: 20,
      min_every: 1
    }

    start_supervised!({Watches, name: name, cfg: Map.merge(base, cfg)})
    name
  end

  defp by_cmd(map), do: fn cmd, _, _, _ -> Map.fetch!(map, cmd) end

  defp spec(name, extra \\ %{}),
    do:
      Map.merge(
        %{
          name: name,
          check: "squeue",
          done_when: %{regex: "DONE"},
          fail_when: %{regex: "FAILED"},
          wake: "look",
          every: 60
        },
        extra
      )

  defp reg(hub, s, owner \\ "s1"), do: Watches.register(hub, s, %{owner: owner, node: owner})

  test "a check command that cannot run (exit 127) does not count toward the guard" do
    hub = start(%{run: by_cmd(%{"bad" => r("FAILED: command not found", 127)})})
    for i <- 1..3, do: {:ok, _, _} = reg(hub, spec("f#{i}", %{check: "bad", fail_when: %{exit_code: 2}}))
    assert %{"default" => %{"state" => state}} = Watches.guards(hub)
    refute state == "tripped"
  end

  test "hub crash keeps armed watches and tripped guards" do
    hub = start(%{run: by_cmd(%{"squeue" => r("RUNNING"), "bad" => r("FAILED", 2)})})
    for i <- 1..3, do: {:ok, _, _} = reg(hub, spec("f#{i}", %{check: "bad", fail_when: %{exit_code: 2}}))
    {:ok, _, _} = reg(hub, spec("live"))
    assert %{"default" => %{"state" => "tripped"}} = Watches.guards(hub)
    old = Process.whereis(hub)
    Process.exit(old, :kill)
    Process.sleep(50)
    assert Process.whereis(hub) not in [nil, old]
    assert [%{"name" => "live"}] = Watches.list(hub)
    assert %{"default" => %{"state" => "tripped"}} = Watches.guards(hub)
    # the surviving watch still reaches the new hub (acquire budget and end guard accounting)
    assert {:ok, _} = Watches.check_now(hub, "live")
    assert {:error, "name_taken" <> _} = reg(hub, spec("live"))
  end

  test "runaway hard stop blocks registration and submits" do
    me = self()

    hub =
      start(%{
        run: by_cmd(%{"bad" => r("FAILED", 2)}),
        hard_stop: fn g, text -> send(me, {:hard_stop, g, text}) end,
        guard_config: fn _ -> %{"submit_regex" => "^sbatch"} end
      })

    for i <- 1..9, do: {:ok, _, _} = reg(hub, spec("f#{i}", %{check: "bad", fail_when: %{exit_code: 2}}))
    assert_receive {:hard_stop, "default", text}
    assert text =~ "hard-stopped"
    assert_receive {:emit, "watch.guard", _, %{"kind" => "hard", "why" => %{"fail_log" => [_ | _]}}, _}
    assert {:error, "Blocked" <> _} = reg(hub, spec("f10", %{check: "bad", fail_when: %{exit_code: 2}}))
    assert %{block: true, hard: true} = Watches.submit_verdict(hub, "sbatch x", "n1")
    assert %{block: true, hard: true} = Watches.submit_verdict(hub, "sbatch x", "n1")
    # a hard trip clears only by the manager
    Watches.on_diagnosis(hub, "s1", "fact", false)
    assert %{"default" => %{"kind" => "hard"}} = Watches.guards(hub)
    Watches.on_diagnosis(hub, "mgr", "dead_end", true)
    assert %{"default" => %{"state" => "ok"}} = Watches.guards(hub)
  end

  test "advisory submit verdict blocks once per node; invalid regex never matches" do
    cfgs = %{"default" => %{"submit_regex" => "^sbatch"}, "odd" => %{"submit_regex" => "("}}
    hub = start(%{run: by_cmd(%{"bad" => r("FAILED", 2)}), guard_config: &cfgs[&1]})
    for i <- 1..3, do: {:ok, _, _} = reg(hub, spec("f#{i}", %{check: "bad", fail_when: %{exit_code: 2}}))
    for i <- 1..3, do: {:ok, _, _} = reg(hub, spec("o#{i}", %{check: "bad", fail_when: %{exit_code: 2}, guard: "odd"}))
    assert %{block: true, hard: false, reason: reason} = Watches.submit_verdict(hub, "sbatch run.sh", "n1")
    assert reason =~ "Advisory"
    assert %{block: false} = Watches.submit_verdict(hub, "sbatch run.sh", "n1")
    assert %{block: true} = Watches.submit_verdict(hub, "sbatch run.sh", "n2")
    assert %{block: false} = Watches.submit_verdict(hub, "ls", "n3")
    assert %{"odd" => %{"state" => "tripped"}} = Watches.guards(hub)
    # an owner's own diagnosis clears an advisory trip
    Watches.on_diagnosis(hub, "s1", "fact", false)
    assert %{"default" => %{"state" => "ok"}} = Watches.guards(hub)
  end

  test "stalled and idle alerts" do
    {now, adv} = clock()
    run = by_cmd(%{"squeue" => r("RUNNING"), "du" => r("100"), "util" => r("1")})
    hub = start(%{run: run, now: now})

    {:ok, _, _} =
      reg(
        hub,
        spec("st", %{
          stalled_when: %{size_cmd: "du", no_log_growth: 60},
          idle_when: %{cmd: "util", threshold: 5, for: 60, grace: 0, every: 1}
        })
      )

    adv.(120_000)
    {:ok, _} = Watches.check_now(hub, "st")
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "stalled"}, _}
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "idle"}, _}
    assert_receive {:wake, "s1", _, %{"kinds" => kinds}, :steer}, 1000
    assert "stalled" in kinds
  end

  test "near_limit and expiry" do
    {now, adv} = clock()
    hub = start(%{run: by_cmd(%{"squeue" => r("RUNNING")}), now: now})
    {:ok, _, _} = reg(hub, spec("lim", %{max_runtime: "1h"}))
    adv.(31 * 60_000)
    {:ok, _} = Watches.check_now(hub, "lim")
    assert_receive {:emit, "watch.event", _, %{"kind" => "near_limit"}, _}
    adv.(30 * 60_000)
    {:ok, %{"state" => "expired"}} = Watches.check_now(hub, "lim")
    assert_receive {:emit, "watch.event", _, %{"kind" => "expired"}, _}
  end

  test "a stopped owner hands the wake to its parent" do
    hub =
      start(%{
        run: by_cmd(%{"squeue" => r("DONE")}),
        resolve_owner: fn
          "s1" -> {"p1", "stopped"}
          o -> {o, nil}
        end
      })

    {:ok, _, _} = reg(hub, spec("j"))
    assert_receive {:wake, "p1", text, _, _}, 1000
    assert text =~ "re-owned"
    assert_receive {:emit, "watch.registered", "p1", %{"owner_history" => [%{"owner" => "s1"}]}, nil}
  end

  test "wakes for an away owner are held, persisted and redelivered on resume" do
    me = self()
    {:ok, mode} = Agent.start_link(fn -> :pending_resume end)

    wake = fn o, text, d, m ->
      send(me, {:wake_try, o})
      Agent.get(mode, & &1) == :delivered && send(me, {:wake, o, text, d, m})
      Agent.get(mode, & &1)
    end

    hub = start(%{run: by_cmd(%{"squeue" => r("DONE")}), wake: wake})
    {:ok, _, _} = reg(hub, spec("j"))
    assert_receive {:wake_try, "s1"}, 1000
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "done", "wake" => wid}, _}, 1000
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "held", "wakes" => [^wid]}, _}, 1000
    Agent.update(mode, fn _ -> :delivered end)
    Watches.owner_resumed(hub, "s1")
    assert_receive {:wake, "s1", text, %{"kinds" => ["done"]}, _}, 5_000
    assert text =~ "DONE"
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered", "wakes" => [^wid]}, _}, 1000
  end

  test "held wakes come back from the projection on restore" do
    hub = start(%{run: by_cmd(%{"squeue" => r("x")})})
    s = Polianka.Watches.Core.normalize(spec("j"), min_every: 1)

    row = %{
      "id" => "w1",
      "name" => "j",
      "owner" => "s1",
      "spec" => JSON.encode!(s),
      "state" => "done",
      "created_at" => "2026-01-01T00:00:00Z",
      "held_wakes" => [%{"kind" => "done", "digest" => "j DONE"}]
    }

    assert {:ok, 0} = Watches.restore(hub, [row], [])
    Watches.owner_resumed(hub, "s1")
    assert_receive {:wake, "s1", "j DONE", _, _}, 1000
    # the row's copy of the held wake is cleared by a registered payload without it
    assert_receive {:emit, "watch.registered", "s1", w, nil}, 1000
    refute Map.has_key?(w, "held_wakes")
  end

  test "a row from before v3 (integer held_wakes, no held, no checkpoint) restores and rearms" do
    hub = start(%{run: by_cmd(%{"squeue" => r("RUNNING")})})
    s = Polianka.Watches.Core.normalize(spec("old"), min_every: 1)

    row = %{
      "id" => "w_old",
      "name" => "old",
      "owner" => "s1",
      "spec" => JSON.encode!(s),
      "state" => "armed",
      "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "held_wakes" => 2
    }

    assert {:ok, 1} = Watches.restore(hub, [row], [])
    assert [%{"id" => "w_old", "state" => "armed"} = w] = Watches.list(hub)
    refute Map.has_key?(w, "held_wakes")
  end

  defp ev(i, type, p),
    do: %{
      "id" => "e#{i}",
      "topic" => "t_1",
      "node" => "s1",
      "ts" => "2026-11-10T00:00:0#{i}.000Z",
      "received_at" => "2026-11-10T00:00:0#{i}.000Z",
      "type" => type,
      "payload" => JSON.decode!(JSON.encode!(p))
    }

  test "wakes survive a node restart through the outbox: the transition event opens the row, restore redelivers it" do
    hub = start(%{run: by_cmd(%{"squeue" => r("DONE")}), wake: fn _, _, _, _ -> :pending_resume end})
    {:ok, _, _} = reg(hub, spec("j"))
    assert_receive {:emit, "watch.registered", "s1", w, nil}, 2000
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "done", "wake" => wid} = done, _}, 2000
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "held"} = held, _}, 2000

    proj =
      Polianka.Projection.new()
      |> Polianka.Projection.apply(ev(1, "watch.registered", w))
      |> Polianka.Projection.apply(ev(2, "watch.event", done))

    assert [%{"id" => ^wid, "state" => "queued", "owner" => "s1", "kind" => "done"}] =
             Polianka.Projection.rows(proj, "watch_wakes")

    proj = Polianka.Projection.apply(proj, ev(3, "watch.event", held))
    assert [%{"state" => "held"} = wk] = Polianka.Projection.rows(proj, "watch_wakes")
    # the wake bookkeeping event is not a watch transition
    assert [%{"state" => "done", "last_kind" => "done"} = row] = Polianka.Projection.rows(proj, "watches")
    # rows read back from SQLite carry JSON text
    row = Map.update!(row, "spec", &JSON.encode!/1)
    me = self()

    hub2 =
      start(%{
        run: by_cmd(%{"squeue" => r("x")}),
        wake: fn o, text, d, _ ->
          send(me, {:wake2, o, text, d})
          :delivered
        end
      })

    assert {:ok, 0} = Watches.restore(hub2, [row], [], [wk])
    Watches.restore(hub2, [row], [], [wk])
    assert_receive {:wake2, "s1", text, %{"kinds" => ["done"]}}, 1000
    assert text =~ "j — DONE"
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered", "wakes" => [^wid]}, _}, 1000
    refute_receive {:wake2, _, _, _}, 200

    proj =
      Polianka.Projection.apply(
        proj,
        ev(4, "watch.event", %{"watch" => "x", "kind" => "wake", "wakes" => [wid], "state" => "delivered"})
      )

    assert [%{"state" => "delivered"}] = Polianka.Projection.rows(proj, "watch_wakes")
  end

  test "a slow check does not hide the watch: get, list and edit answer while it runs" do
    me = self()

    run = fn
      "slow", _, _, _ ->
        send(me, {:slow_started, self()})
        receive(do: (:go -> r("RUNNING")))

      cmd, _, _, _ ->
        by_cmd(%{"squeue" => r("RUNNING")}).(cmd, nil, nil, nil)
    end

    hub = start(%{run: run})
    {:ok, _, _} = reg(hub, spec("s"))
    {:ok, _} = Watches.edit(hub, "s", %{every: 120})
    pid = GenServer.call(hub, {:lookup, "s"})
    :sys.replace_state(pid, fn st -> put_in(st.w["spec"]["check"], "slow") end)
    check = Task.async(fn -> Watches.check_now(hub, "s") end)
    assert_receive {:slow_started, probe}, 1000
    {t, ws} = :timer.tc(fn -> Watches.list(hub) end)
    assert t < 500_000
    assert [%{"name" => "s"}] = ws
    assert {:ok, %{"spec" => %{"every" => 60}}} = Watches.edit(hub, "s", %{every: 60})
    send(probe, :go)
    assert {:ok, %{"state" => "armed"}} = Task.await(check)
  end

  test "a slow host wake does not block the hub or the watches, the queue times it out and tries again" do
    me = self()

    wake = fn _, _, _, _ ->
      send(me, :wake_try)
      Process.sleep(5_000)
      :delivered
    end

    hub = start(%{run: by_cmd(%{"squeue" => r("DONE"), "q2" => r("RUNNING")}), wake: wake, wake_timeout_ms: 100})
    {:ok, _, _} = reg(hub, spec("a"))
    Process.sleep(60)
    {t, {:ok, _, _}} = :timer.tc(fn -> reg(hub, spec("b", %{check: "q2"})) end)
    assert t < 1_000_000
    for _ <- 1..2, do: assert_receive(:wake_try, 3_000)
  end

  test "a crashed watch restarts from its last heartbeat, and is removed after repeated crashes" do
    hub = start(%{run: by_cmd(%{"squeue" => r("RUNNING")})})
    {:ok, _, _} = reg(hub, spec("c"))

    for _ <- 1..3 do
      pid = GenServer.call(hub, {:lookup, "c"})
      Process.exit(pid, :boom)

      assert_receive {:emit, "watch.event", "s1",
                      %{"kind" => "restarted", "digest" => "restarted after watch process crashed" <> _}, _},
                     1000

      new = GenServer.call(hub, {:lookup, "c"})
      assert is_pid(new) and new != pid
      assert %{"name" => "c", "state" => "armed"} = Watches.get(hub, "c")
    end

    refute_received {:emit, "watch.removed", _, _, _}
    Process.exit(GenServer.call(hub, {:lookup, "c"}), :boom)
    assert_receive {:emit, "watch.removed", "s1", %{"reason" => "watch process crashed" <> _}, _}, 1000
    assert_receive {:wake, "s1", text, %{"kinds" => ["error"]}, :steer}, 1000
    assert text =~ "stopped unexpectedly"
  end

  test "a watch that stops checking is killed and restarted by the overdue sweep" do
    {now, adv} = clock()
    hub = start(%{now: now, run: by_cmd(%{"squeue" => r("RUNNING")})})
    {:ok, _, _} = reg(hub, spec("stuck"))
    pid = GenServer.call(hub, {:lookup, "stuck"})
    # a hung check: the watch process is busy and its timer never fires
    :sys.suspend(pid)
    send(Process.whereis(hub), :sweep)
    Process.sleep(20)
    assert GenServer.call(hub, {:lookup, "stuck"}) == pid
    adv.(60_000 + 120_000 + 120_000 + 1_000)
    send(Process.whereis(hub), :sweep)

    assert_receive {:emit, "watch.event", "s1",
                    %{"kind" => "restarted", "digest" => "restarted after it stopped checking" <> _}, _},
                   1000

    new = GenServer.call(hub, {:lookup, "stuck"})
    assert is_pid(new) and new != pid and not Process.alive?(pid)
  end

  test "runner: timeout kills the whole process tree" do
    marker = "100.#{System.unique_integer([:positive])}"
    res = Runner.run("sleep #{marker} & sleep #{marker}", System.tmp_dir!(), 300, %{})
    assert res.error and res.exit == nil and res.stderr =~ "timeout"
    Polianka.TestWait.until(fn -> System.cmd("pgrep", ["-f", "sleep #{marker}"]) |> elem(0) == "" end)
  end

  test "runner: bwrap argv" do
    argv = Runner.check_argv("ls", "/", sandbox: true, bwrap: "/usr/bin/bwrap")
    assert hd(argv) == "/usr/bin/bwrap"
    assert "--die-with-parent" in argv and "--unshare-pid" in argv
    assert Enum.take(argv, -4) == ["--", "bash", "-lc", "ls"]
    assert "/tmp" in argv and "--tmpfs" in argv
    assert ["--tmpfs", "/dev/shm"] in Enum.chunk_every(argv, 2, 1)
    assert ["--tmpfs", "/tmp"] in Enum.chunk_every(argv, 2, 1)
    assert Runner.check_argv("ls", "/", []) == ["bash", "-lc", "ls"]
  end

  test "a raising wake is retried by the queue until it delivers, with no held state" do
    me = self()
    {:ok, mode} = Agent.start_link(fn -> :raise end)

    wake = fn o, text, d, m ->
      send(me, :wake_try)
      if Agent.get(mode, & &1) == :raise, do: raise("host down")
      send(me, {:wake, o, text, d, m})
      :delivered
    end

    hub = start(%{run: by_cmd(%{"squeue" => r("DONE")}), wake: wake, batch_ms: 5})
    {:ok, _, _} = reg(hub, spec("j"))
    # generous: the first check and the retries are timer-driven and slow down under a full-suite load
    for _ <- 1..3, do: assert_receive(:wake_try, 10_000)
    refute_received {:wake, _, _, _, _}
    refute_received {:emit, "watch.event", _, %{"kind" => "wake", "state" => "held"}, _}
    Agent.update(mode, fn _ -> :ok end)
    assert_receive {:wake, "s1", text, %{"kinds" => ["done"]}, _}, 10_000
    assert text =~ "DONE"
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 5_000
  end

  test "killing the hub mid-wake still delivers exactly once" do
    me = self()

    wake = fn o, _text, _d, _m ->
      send(me, {:wake_started, self()})
      receive do: (:go -> :ok)
      send(me, {:wake, o})
      :delivered
    end

    hub = start(%{run: by_cmd(%{"squeue" => r("DONE")}), wake: wake})
    {:ok, _, _} = reg(hub, spec("j"))
    assert_receive {:wake_started, task}, 1000
    old = Process.whereis(hub)
    Process.exit(old, :kill)
    Process.sleep(50)
    assert Process.whereis(hub) not in [nil, old]
    send(task, :go)
    assert_receive {:wake, "s1"}, 1000
    Process.sleep(100)
    refute_received {:wake, _}
    refute_received {:wake_started, _}
    assert :sys.get_state(hub).wakes == %{}
  end

  test "a checkpoint keeps the live counters across a node restart and the downtime does not count against max_runtime" do
    {now, adv} = clock()
    hub = start(%{run: by_cmd(%{"squeue" => r("RUNNING")}), now: now})
    {:ok, _, _} = reg(hub, spec("c", %{max_runtime: "2h"}))
    assert_receive {:emit, "watch.registered", "s1", w, nil}, 1000
    adv.(300_000)
    {:ok, _} = Watches.check_now(hub, "c")
    # the heartbeat carrying the new state reaches the hub just after check_now answers
    Process.sleep(50)
    send(Process.whereis(hub), :checkpoint)

    assert_receive {:emit, "watch.event", "s1",
                    %{"kind" => "checkpoint", "state" => %{"checks" => %{"count" => 2}}} = ck, _},
                   1000

    # nothing new checked: no second checkpoint
    send(Process.whereis(hub), :checkpoint)
    refute_receive {:emit, "watch.event", _, %{"kind" => "checkpoint"}, _}, 200

    proj =
      Polianka.Projection.new()
      |> Polianka.Projection.apply(ev(1, "watch.registered", w))
      |> Polianka.Projection.apply(ev(2, "watch.event", ck))

    assert [%{"state" => "armed", "checkpoint" => c, "last_check_at" => last, "next_check_at" => nxt} = row] =
             Polianka.Projection.rows(proj, "watches")

    assert c != nil and last != nil and nxt != nil
    # the node was down 3 h: without the checkpoint the 2 h max_runtime would expire the watch at once
    t = now.() + 3 * 3_600_000
    row = Map.update!(row, "spec", &JSON.encode!/1)
    w2 = Polianka.Watches.Core.from_row(row, t)
    assert w2["checks"]["count"] == 2 and w2["paused_s"] == 10_800
    assert {_, []} = Polianka.Watches.Step.limits(w2, [], nil, t)
    assert {_, [{:end, "expired", _, _}]} = Polianka.Watches.Step.limits(Map.put(w2, "paused_s", 0), [], nil, t)
  end

  test "restore twice does not duplicate held wakes" do
    hub = start(%{run: by_cmd(%{"squeue" => r("x")})})
    s = Polianka.Watches.Core.normalize(spec("j"), min_every: 1)

    row = %{
      "id" => "w1",
      "name" => "j",
      "owner" => "s1",
      "spec" => JSON.encode!(s),
      "state" => "done",
      "created_at" => "2026-01-01T00:00:00Z",
      "held_wakes" => [%{"kind" => "done", "digest" => "j DONE", "at" => "2026-01-01T00:00:00Z"}]
    }

    Watches.restore(hub, [row], [])
    Watches.restore(hub, [row], [])
    Watches.owner_resumed(hub, "s1")
    assert_receive {:wake, "s1", "j DONE", _, _}, 1000
  end

  defp sbx_input(network) do
    d = Path.join(System.tmp_dir!(), "wsbx_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(d, "wt"))
    on_exit(fn -> File.rm_rf(d) end)
    access = %{"network" => network}

    {d,
     Polianka.Sandbox.Session.input(
       id: "s1",
       access: access,
       cwd: Path.join(d, "wt"),
       run: Path.join(d, "run"),
       home: Path.join(d, "home"),
       user_home: d,
       landlock: nil,
       role: "worker"
     )}
  end

  test "a sandboxed owner's check runs inside its sandbox, network off" do
    me = self()
    {d, inp} = sbx_input(false)

    hub =
      start(%{
        run: fn cmd, _, _, _ ->
          send(me, {:host_run, cmd})
          r("RUNNING")
        end,
        run_sandboxed: fn cmd, _, _, _, o ->
          send(me, {:sbx_run, cmd, o[:argv]})
          r("RUNNING")
        end,
        scope_of: fn _ -> %{sandbox: inp, roots: [d]} end,
        sandboxed: true
      })

    {:ok, _, _} = reg(hub, spec("s", %{cwd: Path.join(d, "wt")}))
    assert_receive {:sbx_run, "squeue", argv}, 1000
    assert "--die-with-parent" in argv and "--unshare-net" in argv
    assert Enum.take(argv, -3) == ["bash", "-lc", "squeue"]
    refute_received {:host_run, _}
  end

  test "a sandboxed hub refuses checks when the owner's sandbox is unknown or can't be built" do
    me = self()

    for scope <- [fn _ -> nil end, fn _ -> %{sandbox: %{bogus: true}, roots: []} end] do
      hub =
        start(%{
          run: fn cmd, _, _, _ ->
            send(me, {:host_run, cmd})
            r("RUNNING")
          end,
          run_sandboxed: fn cmd, _, _, _, _ ->
            send(me, {:sbx_run, cmd})
            r("RUNNING")
          end,
          scope_of: scope,
          sandboxed: true
        })

      _ = reg(hub, spec("x#{System.unique_integer([:positive])}"))
      Process.sleep(150)
      refute_received {:host_run, _}
      refute_received {:sbx_run, _}
    end
  end

  # an owner whose scope can't be resolved yet: each check is refused with the reason (never run unsandboxed),
  # and the same armed watch runs in the sandbox on the first check after the scope resolves
  defp unknown_then_resolves(kind, extra, expect, d, inp) do
    me = self()
    counter = start_supervised!({Agent, fn -> 0 end})

    hub =
      start(%{
        run: fn cmd, _, _, _ ->
          send(me, {:host_run, cmd})
          r("RUNNING")
        end,
        run_sandboxed: fn cmd, _, _, _, o ->
          send(me, {:sbx_run, cmd, o[:argv]})
          r("RUNNING")
        end,
        scope_of: fn _ ->
          n = Agent.get_and_update(counter, &{&1, &1 + 1})

          if n < 3,
            do: {:error, "the session's runtime did not answer within 10 s"},
            else: {:ok, %{sandbox: inp, roots: [d]}}
        end,
        sandboxed: true
      })

    # a bare spec: the default check, done and fail fields would override the kind's own check
    name = "#{kind}-#{System.unique_integer([:positive])}"
    {:ok, _, _} = reg(hub, Map.merge(%{name: name, kind: kind, wake: "look", every: 1, cwd: Path.join(d, "wt")}, extra))

    # run the checks now instead of waiting out the error backoff (1 s, 2 s, 4 s): three refusals, then the scope resolves
    for _ <- 1..3, do: {:ok, _} = Watches.check_now(hub, name)
    # the third consecutive error alert names the reason the scope could not be resolved
    assert_receive {:emit, "watch.event", _, _, tk}, 5_000
    assert tk =~ "sandbox is unknown: the session's runtime did not answer within 10 s"
    {:ok, _} = Watches.check_now(hub, name)
    assert_receive {:sbx_run, cmd, argv}, 15_000
    assert cmd =~ expect
    assert "--unshare-net" in argv
    refute_received {:host_run, _}
  end

  test "a sandboxed timer watch names the unknown scope, then runs in the sandbox once it resolves" do
    {d, inp} = sbx_input(false)
    unknown_then_resolves("timer", %{in: "1h"}, "date +%s", d, inp)
  end

  test "a sandboxed file watch names the unknown scope, then runs in the sandbox once it resolves" do
    {d, inp} = sbx_input(false)
    unknown_then_resolves("file", %{path: Path.join(d, "done.txt")}, "[ -e", d, inp)
  end

  # the runtime stops answering after the owner's scope was read at arm: checks reuse that scope for up to 10 min,
  # each reuse logged as a feed event and shown as a quiet note; past 10 min they are refused with the reason
  defp reuse_scope(kind, extra, expect, d, inp) do
    me = self()
    {now, adv} = clock()
    mode = start_supervised!({Agent, fn -> :ok end})

    hub =
      start(%{
        now: now,
        run: fn cmd, _, _, _ ->
          send(me, {:host_run, cmd})
          r("RUNNING")
        end,
        run_sandboxed: fn cmd, _, _, _, o ->
          send(me, {:sbx_run, cmd, o[:argv]})
          r("RUNNING")
        end,
        scope_of: fn _ ->
          case Agent.get(mode, & &1) do
            :ok -> {:ok, %{sandbox: inp, roots: [d]}}
            :timeout -> {:timeout, "the session's runtime did not answer within 10 s"}
          end
        end,
        sandboxed: true
      })

    name = "#{kind}-#{System.unique_integer([:positive])}"

    {:ok, _, _} =
      reg(hub, Map.merge(%{name: name, kind: kind, wake: "look", every: 60, cwd: Path.join(d, "wt")}, extra))

    assert_receive {:sbx_run, cmd, _}, 1000
    assert cmd =~ expect
    pid = GenServer.call(hub, {:lookup, name})

    check = fn ->
      {:ok, w, res} = GenServer.call(pid, :check_now, 660_000)
      {w, res}
    end

    # the runtime stops answering: the check runs in the scope read at arm, logged with a quiet note
    Agent.update(mode, fn _ -> :timeout end)
    adv.(60_000)
    {w, _} = check.()
    assert_receive {:sbx_run, _, _}, 1000
    assert_receive {:emit, "watch.registered", _, _, tk} when is_binary(tk), 1000
    assert tk =~ "owner scope reused (the session's runtime did not answer within 10 s)"
    assert w["alerts"]["scope"]["note"] =~ "scope reused"

    # every further reuse is logged again
    adv.(60_000)
    {w, _} = check.()
    assert_receive {:sbx_run, _, _}, 1000
    assert_receive {:emit, "watch.registered", _, _, tk2} when is_binary(tk2), 1000
    assert tk2 =~ "owner scope reused"
    assert w["alerts"]["scope"]["note"] =~ "scope reused"

    # more than 10 min after the scope was read: refused with the reason, and the note clears
    adv.(600_001 - 120_000)
    {w, res} = check.()
    refute_received {:sbx_run, _, _}
    assert res.error

    assert res.stderr =~
             "the owner's sandbox is unknown: the session's runtime did not answer within 10 s; the last good scope is over 10 min old"

    assert w["alerts"]["scope"] == nil

    # the owner's scope is read again: the check runs in the sandbox
    Agent.update(mode, fn _ -> :ok end)
    adv.(60_000)
    {w, _} = check.()
    assert_receive {:sbx_run, _, _}, 1000
    assert w["alerts"]["scope"] == nil
    refute_received {:host_run, _}
  end

  test "a timer watch reuses the last good owner scope for 10 min on a runtime timeout, then fails closed" do
    {d, inp} = sbx_input(false)
    reuse_scope("timer", %{in: "1h"}, "date +%s", d, inp)
  end

  test "a file watch reuses the last good owner scope for 10 min on a runtime timeout, then fails closed" do
    {d, inp} = sbx_input(false)
    reuse_scope("file", %{path: Path.join(d, "done.txt")}, "[ -e", d, inp)
  end

  test "a runtime timeout before any owner scope was read is refused with that reason, never run unsandboxed" do
    me = self()
    {d, _inp} = sbx_input(false)
    name = "timeout-first-#{System.unique_integer([:positive])}"

    hub =
      start(%{
        run: fn cmd, _, _, _ ->
          send(me, {:host_run, cmd})
          r("RUNNING")
        end,
        run_sandboxed: fn cmd, _, _, _, _ ->
          send(me, {:sbx_run, cmd})
          r("RUNNING")
        end,
        scope_of: fn _ -> {:timeout, "the session's runtime did not answer within 10 s"} end,
        sandboxed: true
      })

    {:ok, _, _} = reg(hub, Map.merge(spec(name), %{cwd: Path.join(d, "wt")}))
    pid = GenServer.call(hub, {:lookup, name})
    {:ok, _w, res} = GenServer.call(pid, :check_now, 660_000)
    assert res.error

    assert res.stderr =~
             "the owner's sandbox is unknown: the session's runtime did not answer within 10 s; no scope was read before to reuse"

    refute_received {:sbx_run, _}
    refute_received {:host_run, _}
  end

  test "a scope error other than a timeout is refused at once and never reuses the last good scope" do
    me = self()
    {d, inp} = sbx_input(false)
    mode = start_supervised!({Agent, fn -> :ok end})
    name = "gone-#{System.unique_integer([:positive])}"

    hub =
      start(%{
        run: fn cmd, _, _, _ ->
          send(me, {:host_run, cmd})
          r("RUNNING")
        end,
        run_sandboxed: fn cmd, _, _, _, _ ->
          send(me, {:sbx_run, cmd})
          r("RUNNING")
        end,
        scope_of: fn _ ->
          case Agent.get(mode, & &1) do
            :ok -> {:ok, %{sandbox: inp, roots: [d]}}
            :gone -> {:error, "the session was removed"}
          end
        end,
        sandboxed: true
      })

    {:ok, _, _} = reg(hub, Map.merge(spec(name), %{cwd: Path.join(d, "wt")}))
    assert_receive {:sbx_run, _}, 1000
    pid = GenServer.call(hub, {:lookup, name})
    Agent.update(mode, fn _ -> :gone end)
    {:ok, w, res} = GenServer.call(pid, :check_now, 660_000)
    assert res.error
    assert res.stderr =~ "the owner's sandbox is unknown: the session was removed"
    refute_received {:sbx_run, _}
    assert w["alerts"]["scope"] == nil
  end

  test "watches killed mid-check release their inflight slot" do
    me = self()

    run = fn
      "hang", _, _, _ ->
        send(me, {:hanging, self()})
        Process.sleep(:infinity)

      _, _, _, _ ->
        r("RUNNING")
    end

    hub = start(%{run: run, max_parallel: 2})
    for i <- 1..4, do: spawn(fn -> reg(hub, spec("h#{i}", %{check: "hang"})) end)

    for _ <- 1..2 do
      assert_receive {:hanging, pid}, 2000
      Process.exit(pid, :kill)
    end

    # the freed slots go to the two watches that were waiting
    assert_receive {:hanging, _}, 3000
    assert_receive {:hanging, _}, 3000
  end
end
