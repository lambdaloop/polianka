defmodule Polianka.Watches.ReconcilerTest do
  # spec c11, c14: the watch reconciler is the one writer of the watch seen half and of watch wakes
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  alias Polianka.Records.{Reconciler, ReconcilerKit, Store}
  alias Polianka.Watches
  alias Polianka.Watches.{Core, Monitor, Records, Verdict}

  @topic "t1"
  @spec_ %{name: "job", check: "squeue", done_when: %{regex: "DONE"}, wake: "check results", every: 1}
  @caller %{owner: "s1", node: "s1"}

  defp r(out, exit \\ 0), do: %{exit: exit, stdout: out, stderr: "", ms: 1, error: exit != 0}

  defp hub(store, run, cfg \\ %{}) do
    # one atom per test hub, test-only
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"wrc_#{System.unique_integer([:positive])}"
    me = self()

    base = %{
      emit: fn _, _, _, _ -> :ok end,
      wake: fn o, text, _d, _mode ->
        send(me, {:wake, o, text})
        :delivered
      end,
      batch_ms: 20,
      min_every: 1,
      topic: @topic,
      records_store: store,
      records_wait_ms: 5_000,
      run: run
    }

    start_supervised!({Watches, name: name, cfg: Map.merge(base, cfg)})
    name
  end

  defp runner(store, hub, state \\ %{}, opts \\ []) do
    ReconcilerKit.start_runner(
      store,
      opts ++
        [
          reconciler: Polianka.Watches.Reconciler,
          state: Map.merge(%{store: store, hub_for: fn @topic -> hub end}, state),
          kinds: ["watch"],
          owner: Records.owner(@topic)
        ]
    ).runner
  end

  defp clock do
    {:ok, a} = Agent.start_link(fn -> 0 end)
    {a, fn -> System.os_time(:millisecond) + Agent.get(a, & &1) end}
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(50) && eventually(f, n - 1)
    end
  end

  defp seen(store, id), do: Store.get(store, "watch", id, "seen")
  defp ended?(store, id), do: match?(%{data: %{"ended" => true}}, seen(store, id))
  defp wakes(store), do: Store.list(store, kind: "wake", half: "request")
  defp want(store, id, f), do: Store.want(store, "session:s1", "watch", id, f)

  defp want_fields(spec, deadline) do
    Records.want_fields(@topic, Core.normalize(spec, min_every: 1), @caller, deadline)
  end

  setup do
    %{store: ReconcilerKit.start_store(:event_store)}
  end

  test "a watch process the hub lost is armed again by the sweep", %{store: store} do
    h = hub(store, fn _, _, _, _ -> r("RUNNING") end)
    runner(store, h, %{}, sweep_ms: 200)
    {:ok, _, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    old = GenServer.call(h, {:lookup, id})

    # the process is gone behind the records' back (not a records removal)
    Watches.unregister_now(h, id, "lost", "test")
    refute Process.alive?(old)
    assert eventually(fn -> is_pid(GenServer.call(h, {:lookup, id})) end)
    assert Watches.get(h, id)["state"] == "armed"
    assert wakes(store) == []
  end

  test "a pass that keeps crashing quarantines the record", %{store: store} do
    id = "w_crash"
    {:ok, _} = want(store, id, want_fields(@spec_, nil))

    ReconcilerKit.start_runner(store,
      reconciler: Polianka.Watches.Reconciler,
      state: %{store: store, hub_for: fn _ -> raise "boom" end},
      kinds: ["watch"],
      owner: Records.owner(@topic)
    )

    assert eventually(fn -> match?(%{state: "quarantined"}, seen(store, id)) end)
  end

  test "an end wakes once across passes and versions; the watch is never armed again", %{store: store} do
    h = hub(store, fn _, _, _, _ -> r("DONE") end)
    run = runner(store, h, %{}, sweep_ms: 100)
    {:ok, _, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    assert eventually(fn -> ended?(store, id) end)

    # more passes: sweeps, hints, and a newer wanted version
    w = Store.get(store, "watch", id, "wanted")
    {:ok, _} = Store.want(store, "session:s1", "watch", id, %{data: w.data, topic: @topic, owner: w.owner})
    for _ <- 1..3, do: send(run, {:enqueue, {"watch", id}})
    assert eventually(fn -> match?(%{seen_version: 2, data: %{"ended" => true}}, seen(store, id)) end)
    Process.sleep(300)

    assert [%{data: %{"verdict" => "done", "session" => "s1"}}] = wakes(store)
    assert GenServer.call(h, {:lookup, id}) == nil
    refute_receive {:wake, _, _}, 200
  end

  describe "deadline (c11 rule 2)" do
    test "a record past its deadline with no watch process expires with one wake", %{store: store} do
      h = hub(store, fn _, _, _, _ -> r("RUNNING") end)
      {:ok, _} = want(store, "w_late", want_fields(@spec_, System.os_time(:millisecond) - 1_000))
      runner(store, h, %{}, sweep_ms: 100)

      assert eventually(fn -> ended?(store, "w_late") end)
      assert %{state: "expired", data: %{"verdict" => "expired", "wake" => true}} = seen(store, "w_late")
      wid = Records.wake_id("w_late", 1, "expired")
      assert [%{id: ^wid}] = wakes(store)
      assert GenServer.call(h, {:lookup, "w_late"}) == nil
      assert Monitor.watch_resolves(store, System.os_time(:millisecond) + 1) == []
    end

    test "a watch whose check always errors is stopped at its deadline", %{store: store} do
      {a, now} = clock()
      h = hub(store, fn _, _, _, _ -> r("ssh: connection refused", 255) end)
      run = runner(store, h, %{now: now})
      {:ok, _, %{"id" => id}} = Watches.register(h, Map.put(@spec_, :max_runtime, "1h"), @caller)
      assert is_pid(GenServer.call(h, {:lookup, id}))

      Agent.update(a, fn _ -> 2 * 3_600_000 end)
      send(run, {:enqueue, {"watch", id}})
      assert eventually(fn -> ended?(store, id) end)
      assert %{state: "expired"} = seen(store, id)
      assert GenServer.call(h, {:lookup, id}) == nil
      assert [_] = Enum.filter(wakes(store), &(&1.data["verdict"] == "expired"))
      assert Monitor.watch_resolves(store, now.()) == []
    end

    # chat-load-fast, 12-09: `main contains 14e3812f` armed with timeout 30m, which only killed one check (cap 600 s):
    # the deadline stayed the 14 d default, so nothing ever timed out and the session slept until Lili said hello
    test "timeout 30m is the deadline: the watch times out, wakes its owner once and the manager", %{store: store} do
      {a, now} = clock()
      me = self()

      h =
        hub(store, fn _, _, _, _ -> r("") end, %{
          manager_line: fn sid, text ->
            send(me, {:manager_line, sid, text})
            :ok
          end
        })

      run = runner(store, h, %{now: now})

      spec = %{
        name: "main-has-14e3812f",
        check: "git log --format=%h main | grep -q 14e3812f && echo yes",
        done_when: %{regex: "yes"},
        wake: "land",
        every: 1,
        timeout: "30m"
      }

      {:ok, _, %{"id" => id}} = Watches.register(h, spec, @caller)

      assert %{"timeout" => 600, "max_runtime" => 1800} =
               Map.take(Core.normalize(spec, min_every: 1), ["timeout", "max_runtime"])

      # the record deadline is max_runtime plus the 10 min reconciler slack
      Agent.update(a, fn _ -> 41 * 60_000 end)
      send(run, {:enqueue, {"watch", id}})
      assert eventually(fn -> ended?(store, id) end)
      assert %{state: "expired"} = seen(store, id)
      assert [w] = Enum.filter(wakes(store), &(&1.data["verdict"] == "expired"))
      assert w.data["session"] == "s1" and w.data["text"] =~ "timed out, condition not met"
      assert_receive {:manager_line, "s1", line}, 1_000
      assert line =~ "timed out" and line =~ "main-has-14e3812f"
      refute_receive {:manager_line, _, _}, 200
      assert length(Enum.filter(wakes(store), &(&1.data["verdict"] == "expired"))) == 1
    end

    test "ablation no_watch_rules: the monitor sees the watch that never resolves", %{store: store} do
      {a, now} = clock()
      h = hub(store, fn _, _, _, _ -> r("ssh: connection refused", 255) end)
      run = runner(store, h, %{now: now, no_watch_rules: true})
      {:ok, _, %{"id" => id}} = Watches.register(h, Map.put(@spec_, :max_runtime, "1h"), @caller)

      Agent.update(a, fn _ -> 2 * 3_600_000 end)
      send(run, {:enqueue, {"watch", id}})
      Process.sleep(300)
      refute ended?(store, id)
      assert [%{id: ^id}] = Monitor.watch_resolves(store, now.())
    end
  end

  test "watches armed with no wanted record are adopted as hub records (backfill)", %{store: store} do
    h = hub(store, fn _, _, _, _ -> r("RUNNING") end, %{tick_ms: 100})
    {:ok, _, %{"id" => id}} = Watches.register_now(h, @spec_, @caller)
    assert Store.get(store, "watch", id, "wanted") == nil

    runner(store, h)
    assert eventually(fn -> match?(%{writer: "hub", reason: "backfill"}, Store.get(store, "watch", id, "wanted")) end)
    assert eventually(fn -> match?(%{state: "ok", reason: "matches"}, seen(store, id)) end)
    assert [_] = Enum.filter(GenServer.call(h, :armed), fn {i, _} -> i == id end)
  end

  describe "backstop (c11 rule 4, tailcycle 12-04)" do
    test "one D2 wake request with a short digest of each watch", %{store: store} do
      h = hub(store, fn _, _, _, _ -> r("RUNNING") end, %{tick_ms: 100, backstop_ms: 400})
      runner(store, h)
      {:ok, _, _} = Watches.register(h, @spec_, @caller)
      {:ok, _, _} = Watches.register(h, %{@spec_ | name: "job2"}, @caller)

      backstops = fn -> Enum.filter(wakes(store), &String.starts_with?(&1.id, "watch:backstop:s1:")) end
      assert eventually(fn -> backstops.() != [] end)
      [b | _] = backstops.()
      text = b.data["text"]
      assert text =~ "no wake for 2 h"
      assert text =~ "- job (" and text =~ "- job2 ("
      assert text =~ "last check" and text =~ "next check"
      # one per window, not one per tick
      Process.sleep(250)
      assert length(backstops.()) == 1
      refute_receive {:wake, _, _}, 100
    end

    test "the same open watches get no second backstop until the repeat window; a new watch does", %{store: store} do
      h = hub(store, fn _, _, _, _ -> r("RUNNING") end, %{tick_ms: 50, backstop_ms: 200, backstop_repeat_ms: 600_000})
      runner(store, h)
      {:ok, _, _} = Watches.register(h, @spec_, @caller)

      backstops = fn -> Enum.filter(wakes(store), &String.starts_with?(&1.id, "watch:backstop:s1:")) end
      assert eventually(fn -> length(backstops.()) == 1 end)
      # several backstop windows pass with the same watch open: still one
      Process.sleep(700)
      assert length(backstops.()) == 1

      {:ok, _, _} = Watches.register(h, %{@spec_ | name: "job2"}, @caller)
      assert eventually(fn -> length(backstops.()) == 2 end)
    end
  end

  describe "wait_session (c11 template)" do
    test "the hub's session_status callback reads the other session" do
      {:ok, st} = Agent.start_link(fn -> "running" end)
      status = fn "s_other", "s1" -> {:ok, %{"state" => Agent.get(st, & &1), "report" => "built it"}} end
      h = hub(nil, fn _, _, _, _ -> raise "no shell for wait_session" end, %{session_status: status})
      spec = %{name: "ws", kind: "wait_session", session: "s_other", wake: "go on", every: 1}
      {:ok, _, %{"id" => id}} = Watches.register(h, spec, @caller)
      assert Watches.get(h, id)["state"] == "armed"

      Agent.update(st, fn _ -> "done" end)
      assert_receive {:wake, "s1", text}, 5_000
      assert text =~ "ws"
    end

    test "a hub without session_status refuses the kind" do
      h = hub(nil, fn _, _, _, _ -> r("") end)
      spec = %{name: "ws", kind: "wait_session", session: "s_other", wake: "go on", every: 1}
      assert {:error, why} = Watches.register(h, spec, @caller)
      assert why =~ "cannot read sessions"
    end
  end

  describe "properties" do
    property "WatchResolves: any record past its deadline ends after one pass, process or not", %{store: store} do
      check all(
              late <- integer(1..100_000),
              armed? <- boolean(),
              max_runs: 25
            ) do
        id = "w_p#{System.unique_integer([:positive])}"
        t = System.os_time(:millisecond)
        {:ok, _} = want(store, id, want_fields(@spec_, t - late))
        hub = if armed?, do: hub_stub()
        st = %{store: store, hub_for: fn _ -> hub end, now: fn -> t end}
        pair = Store.pair(store, "watch", id)
        res = Polianka.Watches.Reconciler.reconcile(pair, id, st)
        assert {:seen, "expired", _, %{"ended" => true}} = res
        ctx = %{store: store, writer: Records.owner(@topic), key: {"watch", id}}
        assert {:ok, _} = Reconciler.write_result(pair, res, ctx)
      end

      assert Monitor.watch_resolves(store, System.os_time(:millisecond)) == []
    end

    property "NoFalseDone: a typed job watch says done only when its last check backs it" do
      s =
        Core.normalize(%{name: "j", kind: "lsf_job", jobs: [1], outputs: ["/x/log"], wake: "w"},
          min_every: 1
        )

      w = Core.new_watch(s, %{owner: "o", node: "o"}, 0, id: "w_1")

      check all(
              active <- integer(0..2),
              done <- integer(0..2),
              exit <- integer(0..2),
              lost <- integer(0..1),
              out <- member_of(["markers=0", "markers=1 first=\"Traceback\"", "missing"])
            ) do
        n = active + done + exit + lost
        stdout = "jobs #{done + exit + lost}/#{n} finished: active=#{active} done=#{done} exit=#{exit} lost=#{lost}\n"
        stdout = stdout <> "output /x/log: #{out}"
        {_w, fx} = Polianka.Watches.Step.run(w, %{result: r(stdout)}, 1_000)

        if match?({:end, "done", _, _}, List.last(fx)) do
          assert Verdict.decide(Verdict.parse(stdout), 1) == :done
          assert exit == 0 and lost == 0 and active == 0 and out == "markers=0"
        end
      end
    end
  end

  # a hub stand-in that answers the reconciler's calls: one live watch process per lookup
  defp hub_stub do
    {:ok, pid} =
      Agent.start_link(fn -> nil end)
      |> then(fn {:ok, _} -> {:ok, spawn_link(fn -> stub_loop() end)} end)

    pid
  end

  defp stub_loop do
    receive do
      {:"$gen_call", from, {:lookup, _}} -> GenServer.reply(from, self())
      {:"$gen_call", from, {:records_reports, _}} -> GenServer.reply(from, [])
      {:"$gen_call", from, {:unregister, _, _}} -> GenServer.reply(from, {:ok, "removed"})
      {:"$gen_call", from, _} -> GenServer.reply(from, :ok)
      _ -> :ok
    end

    stub_loop()
  end
end
