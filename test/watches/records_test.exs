defmodule Polianka.Watches.RecordsTest do
  # spec c11: the watch kind through the records switch (old / shadow / new)
  use ExUnit.Case, async: false

  alias Polianka.Records.{ReconcilerKit, Shadow, Store, Switch}
  alias Polianka.Watches
  alias Polianka.Watches.{Monitor, Records}

  @topic "t1"

  defp r(out), do: %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}

  defp script(outs) do
    {:ok, a} = Agent.start_link(fn -> outs end)

    fn _cmd, _cwd, _t, _env ->
      Agent.get_and_update(a, fn
        [x] -> {x, [x]}
        [x | rest] -> {x, rest}
      end)
    end
  end

  defp hub(store, outs, extra \\ %{}) do
    # one atom per test hub, test-only
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"wr_#{System.unique_integer([:positive])}"
    me = self()

    cfg = %{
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
      run: if(is_function(outs), do: outs, else: script(outs))
    }

    start_supervised!({Watches, name: name, cfg: Map.merge(cfg, extra)})
    name
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(50) && eventually(f, n - 1)
    end
  end

  defp runner(store, hub, opts \\ []), do: ReconcilerKit.start_runner(store, opts ++ runner_opts(hub, store))

  defp runner_opts(hub, store) do
    [
      reconciler: Polianka.Watches.Reconciler,
      state: %{store: store, hub_for: fn @topic -> hub end},
      kinds: ["watch"],
      owner: Records.owner(@topic)
    ]
  end

  @spec_ %{name: "job", check: "squeue", done_when: %{regex: "DONE"}, wake: "check results", every: 1}
  @caller %{owner: "s1", node: "s1"}

  setup do
    Shadow.reset("watch", @topic)
    %{store: ReconcilerKit.start_store(:event_store)}
  end

  test "old mode (the default): the hub arms, no record is written", %{store: store} do
    h = hub(store, [r("RUNNING")])
    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    assert Watches.get(h, id)["state"] == "armed"
    assert Store.get(store, "watch", id, "wanted") == nil
  end

  defp wake_requests(store), do: Store.list(store, kind: "wake", half: "request")

  test "shadow mode: the hub arms and wakes; the reconciler only records and compares", %{store: store} do
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "shadow")
    h = hub(store, [r("RUNNING"), r("DONE")])
    runner(store, h)
    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)

    assert %{state: "active", owner: "node:t1", data: %{"spec" => %{"name" => "job"}}} =
             Store.get(store, "watch", id, "wanted")

    assert eventually(fn -> match?(%{data: %{"ended" => true}}, Store.get(store, "watch", id, "seen")) end)
    seen = Store.get(store, "watch", id, "seen")
    assert seen.state == "done" and seen.data["old_verdict"] == "done" and seen.writer == "node:t1"
    # the hub path wakes; shadow writes no wake request
    assert_receive {:wake, "s1", _}, 5_000
    assert wake_requests(store) == []
    assert %{differ: 0} = Shadow.report("watch", @topic)
  end

  test "shadow mode: a done whose output holds a traceback differs from the records verdict", %{store: store} do
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "shadow")
    log = "step 99 loss 0.1\nTraceback (most recent call last):\n  ValueError\nSuccessfully completed.\n"
    h = hub(store, [r(log)])
    runner(store, h)
    spec = %{@spec_ | check: "cat train.log", done_when: %{regex: "Successfully completed"}}
    assert {:ok, _text, %{"id" => id}} = Watches.register(h, spec, @caller)

    assert eventually(fn -> match?(%{data: %{"ended" => true}}, Store.get(store, "watch", id, "seen")) end)
    seen = Store.get(store, "watch", id, "seen")
    assert seen.state == "failed" and seen.data["old_verdict"] == "done"
    assert %{differ: 1} = Shadow.report("watch", @topic)
  end

  test "new mode: a wake reaches only the D2 wake request, never the hub", %{store: store} do
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
    h = hub(store, [r("RUNNING"), r("DONE")])
    runner(store, h)
    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)

    assert %{state: "done", writer: "node:t1", data: %{"ended" => true}} = await_end(store, id)

    wid = Records.wake_id(id, 1, "done")
    assert [%{id: ^wid, data: %{"effect_key" => ^wid, "verdict" => "done"}}] = wake_requests(store)
    refute_receive {:wake, _, _}, 500
    assert Monitor.no_false_done(store) == []
  end

  defp await_end(store, id) do
    assert eventually(fn -> match?(%{data: %{"ended" => true}}, Store.get(store, "watch", id, "seen")) end)
    Store.get(store, "watch", id, "seen")
  end

  test "new mode: the record is the source; the reconciler arms, edits and removes", %{store: store} do
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
    h = hub(store, [r("RUNNING")])
    runner(store, h)

    assert {:ok, text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    assert text =~ "armed"
    assert %{"state" => "armed", "id" => ^id} = Watches.get(h, id)
    assert %{state: "ok", reason: "armed"} = Store.get(store, "watch", id, "seen")

    assert :ok = Watches.edit(h, id, %{every: 2}, "s1")
    ReconcilerKit.await_seen(store, "watch", id, 2)
    assert Watches.get(h, id)["spec"]["every"] == 2

    assert {:error, _} = Watches.edit(h, id, %{every: "soon"}, "s1")

    assert :ok = Watches.unregister(h, id, "not needed", "s1")
    assert %{state: "gone"} = ReconcilerKit.await_seen(store, "watch", id, 3)
    assert Watches.get(h, id) == nil
  end

  test "new mode: a watch that ended is not armed again", %{store: store} do
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
    h = hub(store, [r("DONE")])
    runner(store, h)

    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    seen = ReconcilerKit.await_seen(store, "watch", id, 1)
    Process.sleep(300)
    assert %{state: "done"} = Store.get(store, "watch", id, "seen")
    assert seen.data["ended"] or Store.get(store, "watch", id, "seen").data["ended"]
    assert Watches.get(h, id) == nil
  end

  test "new mode: a watch record that cannot be written falls back to the hub path, adopted later" do
    {:conn, db} = store = ReconcilerKit.start_store(:conn)
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
    # the session's want fails (a full disk, a store error); the hub's own backfill write still works
    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TRIGGER no_session_watch BEFORE INSERT ON records WHEN NEW.kind = 'watch' AND NEW.writer LIKE 'session:%'
      BEGIN SELECT RAISE(ABORT, 'disk full'); END
      """)

    h = hub(store, [r("RUNNING")], %{tick_ms: 100})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
        send(self(), {:id, id})
      end)

    assert_received {:id, id}
    assert log =~ "watch record not written"
    assert Watches.get(h, id)["state"] == "armed"
    assert eventually(fn -> match?(%{reason: "backfill"}, Store.get(store, "watch", id, "wanted")) end)
  end

  test "new mode: a bad spec is refused before anything is written", %{store: store} do
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
    h = hub(store, [r("RUNNING")])
    assert {:error, msg} = Watches.register(h, Map.put(@spec_, :name, "Bad Name"), @caller)
    assert msg =~ "name"
    assert Store.list(store, kind: "watch") == []
  end

  test "new mode with every hint dropped: the runner's pull still arms the watch once", %{store: store} do
    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
    h = hub(store, [r("RUNNING")])
    runner(store, h, hint_filter: ReconcilerKit.drop_hints(:all), pull_ms: 100)

    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    assert %{state: "ok", reason: "armed"} = ReconcilerKit.await_seen(store, "watch", id, 1)
    assert [%{"id" => ^id}] = Enum.filter(Watches.list(h), &(&1["id"] == id))
  end

  test "flip old -> shadow -> new -> rollback: each watch wakes once, the owner acks every mode", %{store: store} do
    {:ok, flag} = Agent.start_link(fn -> false end)
    on_exit(fn -> Polianka.Config.put_test(:records_rollback, false) end)

    # "echo DONE" ends at its first check; "held" runs until the flag is set
    run = fn cmd, _cwd, _t, _env ->
      if cmd =~ "DONE" or Agent.get(flag, & &1), do: r("DONE"), else: r("RUNNING")
    end

    h = hub(store, run)
    spec = fn name, check -> %{@spec_ | name: name, check: check} end

    reg = fn name, check ->
      {:ok, _, %{"id" => id}} = Watches.register(h, spec.(name, check), @caller)
      id
    end

    _ = reg.("old1", "echo DONE")
    assert Store.list(store, kind: "watch") == []

    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "shadow")
    held = reg.("held", "held")
    assert Switch.applied?(store, "watch", @topic)
    assert %{state: "active"} = Store.get(store, "watch", held, "wanted")

    {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
    runner(store, h)
    new1 = reg.("new1", "echo DONE")
    assert Switch.applied?(store, "watch", @topic)
    assert %{state: "done"} = ReconcilerKit.await_seen(store, "watch", new1, 1)

    # the watch armed in shadow keeps running under new and is not armed twice
    assert %{"state" => "armed"} = Watches.get(h, held)
    # the runner's sweep already acked it ("matches") without arming a second copy
    assert %{state: "ok"} = ReconcilerKit.await_seen(store, "watch", held, 1)
    Agent.update(flag, fn _ -> true end)
    assert eventually(fn -> Store.get(store, "watch", held, "seen").state == "done" end)

    Polianka.Config.put_test(:records_rollback, true)
    back = reg.("back", "echo DONE")
    assert Switch.applied?(store, "watch", @topic)
    assert Store.get(store, "watch", back, "wanted") == nil

    # old1 and back wake through the hub; held (ended under new) and new1 through D2 wake requests
    for _ <- 1..2, do: assert_receive({:wake, "s1", _}, 5_000)
    refute_receive {:wake, _, _}, 500
    assert wake_requests(store) |> Enum.map(& &1.data["watch"]) |> Enum.sort() == Enum.sort([held, new1])
    assert Monitor.no_false_done(store) == []
    assert Monitor.watch_resolves(store, System.os_time(:millisecond)) == []
    assert %{differ: 0} = Shadow.report("watch", @topic)
  end

  describe "rollback (Switch.set to old) hands open records back to the old path" do
    setup %{store: store} do
      {:ok, flag} = Agent.start_link(fn -> false end)
      run = fn _cmd, _cwd, _t, _env -> if Agent.get(flag, & &1), do: r("DONE"), else: r("RUNNING") end
      {:ok, _} = Switch.set(store, "lili", "watch", @topic, "new")
      h = hub(store, run, %{tick_ms: 100})
      %{flag: flag, h: h}
    end

    test "an open new-mode watch runs on under old and wakes through the hub, once", %{store: store, flag: flag, h: h} do
      runner(store, h)
      {:ok, _, %{"id" => id}} = Watches.register(h, @spec_, @caller)
      assert %{state: "ok"} = ReconcilerKit.await_seen(store, "watch", id, 1)

      {:ok, _} = Switch.set(store, "lili", "watch", @topic, "old")
      assert eventually(fn -> Store.get(store, "watch", id, "seen").data["handed_back"] == true end)
      assert %{reason: "handed back to the old path"} = Store.get(store, "watch", id, "seen")

      Agent.update(flag, fn _ -> true end)
      assert_receive {:wake, "s1", text}, 5_000
      assert text =~ "job"
      refute_receive {:wake, _, _}, 500
      assert wake_requests(store) == []
      assert Monitor.watch_resolves(store, System.os_time(:millisecond) + 365 * 86_400_000) == []
    end

    test "a new-mode end the reconciler had not written yet wakes the old way", %{store: store, flag: flag, h: h} do
      ReconcilerKit.start_runner(store, [id: :rb_runner] ++ runner_opts(h, store))
      {:ok, _, %{"id" => id}} = Watches.register(h, @spec_, @caller)
      assert %{state: "ok"} = ReconcilerKit.await_seen(store, "watch", id, 1)

      # the reconciler is gone when the watch ends: the end waits in the hub as a new-mode report
      stop_supervised!(:rb_runner)
      Agent.update(flag, fn _ -> true end)
      assert eventually(fn -> Watches.get(h, id) == nil or Watches.get(h, id)["state"] != "armed" end)
      refute_receive {:wake, _, _}, 300

      {:ok, _} = Switch.set(store, "lili", "watch", @topic, "old")
      assert_receive {:wake, "s1", _}, 3_000
      refute_receive {:wake, _, _}, 500
      assert wake_requests(store) == []
    end
  end
end
