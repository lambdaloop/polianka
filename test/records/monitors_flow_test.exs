defmodule Polianka.Records.MonitorsFlowTest do
  @moduledoc "Lane I end to end: a real runner, the monitors server, and the flip gate over the real Switch."
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit
  import Polianka.Test.MonitorsFx

  alias Polianka.Records.{Monitors, Record, Store, Switch}
  alias Polianka.Records.Monitors.Server

  setup do
    Monitors.unwatch_all()
    :ok
  end

  defp server(opts) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = Module.concat(__MODULE__, "S#{System.unique_integer([:positive])}")
    opts = Keyword.merge([name: name, log: false, first_ms: 3_600_000, slow_dir: nil, switch_store: nil], opts)
    pid = start_supervised!({Server, opts}, id: name)
    {name, pid}
  end

  defp conn_store do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    {db, {:conn, db}}
  end

  defp row(r, prop), do: Enum.find(r.rows, &(&1.prop == prop))

  defp eventually(f, n \\ 100) do
    cond do
      f.() ->
        true

      n == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(f, n - 1)
    end
  end

  test "a reconciler run on the real event store ends with every monitor zero" do
    st = start_store(:event_store)
    start_runner(st)
    data = %{"model" => "a"}
    {:ok, _} = Store.want(st, "lili", "session_settings", "s1", topic: "t1", owner: "node:t1", data: data)
    {:ok, _} = Store.request(st, "hub", "message", "m1", topic: "t1", owner: "node:t1", data: %{"effect_key" => "e1"})
    fail = %{"effect_key" => "e2", "fail" => "no such session"}
    {:ok, _} = Store.request(st, "hub", "message", "m2", topic: "t1", owner: "node:t1", data: fail)
    await_seen(st, "session_settings", "s1", 1)
    await_request_state(st, "message", "m1", "done")
    await_request_state(st, "message", "m2", "failed")

    assert :ok = Monitors.assert_zero(st)
    r = Monitors.run(stores: [st])
    assert Monitors.nonzero(r) == []
    assert row(r, "AtMostOnceToModel").status == :zero
    assert row(r, "OnceEach").status == :zero
  end

  test "the timer runs passes with PubSub absent and keeps the memo between passes" do
    {db, st} = conn_store()
    done = q("wake", "k", state: "done", reason: "woke", seq: 1, updated_ms: 1)
    raw!(db, done)
    {name, _} = server(stores: [st], first_ms: 0, interval_ms: 30)
    # the PubSub of the test app may or may not run: a pass must not depend on it
    assert eventually(fn -> length(Server.history()) >= 2 end)
    assert Monitors.nonzero(Server.result()) == []

    raw!(db, %{done | state: "running", seq: 2, updated_ms: 2})
    r = Server.run_now(name)
    assert row(r, "FinalNeverChanges").status == :nonzero
  end

  test "a pass that raises or exits keeps the last result and the server alive" do
    {_db, st} = conn_store()
    mode = :persistent_term.get({__MODULE__, :mode}, :ok)
    on_exit(fn -> :persistent_term.erase({__MODULE__, :mode}) end)

    stores = fn ->
      case :persistent_term.get({__MODULE__, :mode}, mode) do
        :ok -> [st]
        :raise -> raise "store gone"
        :exit -> exit(:timeout)
      end
    end

    {name, pid} = server(stores: stores)
    good = Server.run_now(name)
    assert %{rows: [_ | _]} = good
    :persistent_term.put({__MODULE__, :mode}, :raise)
    assert Server.run_now(name) == good
    :persistent_term.put({__MODULE__, :mode}, :exit)
    assert Server.run_now(name) == good
    assert Process.alive?(pid)
  end

  test "a restarted server starts clean and passes again" do
    {_db, st} = conn_store()
    {name, pid} = server(stores: [st])
    assert %{rows: _} = Server.run_now(name)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert eventually(fn -> is_pid(Process.whereis(name)) and Process.whereis(name) != pid end)
    assert %{rows: _} = Server.run_now(name)
  end

  test "flip old -> shadow -> new is gated by the monitors, rollback always goes through" do
    {db, st} = conn_store()
    clean = Monitors.run(stores: [st])
    assert Switch.mode(st, "message", "t1") == "old"

    assert {:ok, _} = Monitors.flip(st, "lili", "message", "t1", "shadow", clean)
    assert Switch.mode(st, "message", "t1") == "shadow"
    {:ok, _} = Switch.applied(st, "message", "t1", "shadow running")

    # an open message on the records side, then a monitor of its kind goes nonzero
    {:ok, open} = Store.request(st, "hub", "message", "m1", topic: "t1", owner: "node:t1", data: %{"effect_key" => "e"})
    raw!(db, q("message", "m2", data: %{"model_got" => 2}, owner: "session:a", seq: 100, updated_ms: 1))
    bad = Monitors.run(stores: [st])
    assert "AtMostOnceToModel" in Monitors.nonzero(bad)

    assert {:error, {:monitors, props}} = Monitors.flip(st, "lili", "message", "t1", "new", bad)
    assert "AtMostOnceToModel" in props
    assert Switch.stored_mode(st, "message", "t1") == "shadow"
    # another kind on the topic is not held up
    assert {:ok, _} = Monitors.flip(st, "lili", "session_settings", "t1", "shadow", bad)

    # rollback: the flip back is not gated, the topic runs the old path and has to confirm it
    assert {:ok, _} = Monitors.flip(st, "lili", "message", "t1", "old", bad)
    assert Switch.mode(st, "message", "t1") == "old"
    refute Switch.applied?(st, "message", "t1")
    {:ok, _} = Switch.applied(st, "message", "t1", "old path again")
    assert Switch.applied?(st, "message", "t1")
    # the open record is untouched, for the old path to carry on with
    assert %Record{state: "new", data: %{"effect_key" => "e"}} = Store.get(st, "message", "m1", "request")
    assert open.id == "m1"

    # once the monitor is clean again the flip forward goes through, and on to new
    clean_again = Monitors.run(stores: [])
    clean_again = %{clean_again | rows: Enum.map(clean_again.rows, &%{&1 | status: :zero, hits: []})}
    assert {:ok, _} = Monitors.flip(st, "lili", "message", "t1", "shadow", clean_again)
    assert {:ok, _} = Monitors.flip(st, "lili", "message", "t1", "new", clean_again)
    assert Switch.mode(st, "message", "t1") == "new"
  end
end
