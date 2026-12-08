defmodule Polianka.Watches.RecordsTest do
  # spec c11: the watch kind through records
  use ExUnit.Case, async: false

  alias Polianka.Records.{ReconcilerKit, Store}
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
    %{store: ReconcilerKit.start_store(:event_store)}
  end

  test "a hub without a records store arms on the hub alone" do
    h = hub(nil, [r("RUNNING")])
    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    assert Watches.get(h, id)["state"] == "armed"
  end

  defp wake_requests(store), do: Store.list(store, kind: "wake", half: "request")

  test "a wake reaches only the D2 wake request, never the hub", %{store: store} do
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

  test "the record is the source; the reconciler arms, edits and removes", %{store: store} do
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

  test "a watch that ended is not armed again", %{store: store} do
    h = hub(store, [r("DONE")])
    runner(store, h)

    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    seen = ReconcilerKit.await_seen(store, "watch", id, 1)
    Process.sleep(300)
    assert %{state: "done"} = Store.get(store, "watch", id, "seen")
    assert seen.data["ended"] or Store.get(store, "watch", id, "seen").data["ended"]
    assert Watches.get(h, id) == nil
  end

  test "a watch record that cannot be written falls back to the hub path, adopted later" do
    {:conn, db} = store = ReconcilerKit.start_store(:conn)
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

  test "a bad spec is refused before anything is written", %{store: store} do
    h = hub(store, [r("RUNNING")])
    assert {:error, msg} = Watches.register(h, Map.put(@spec_, :name, "Bad Name"), @caller)
    assert msg =~ "name"
    assert Store.list(store, kind: "watch") == []
  end

  test "with every hint dropped: the runner's pull still arms the watch once", %{store: store} do
    h = hub(store, [r("RUNNING")])
    runner(store, h, hint_filter: ReconcilerKit.drop_hints(:all), pull_ms: 100)

    assert {:ok, _text, %{"id" => id}} = Watches.register(h, @spec_, @caller)
    assert %{state: "ok", reason: "armed"} = ReconcilerKit.await_seen(store, "watch", id, 1)
    assert [%{"id" => ^id}] = Enum.filter(Watches.list(h), &(&1["id"] == id))
  end
end
