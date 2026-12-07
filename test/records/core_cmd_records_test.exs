defmodule Polianka.Records.CoreCmdRecordsTest do
  @moduledoc "Edge commands in `EdgeLink.Core` behind the `adhoc` switch on `_cmd:<edge>` (shared edit E, spec c13)."
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit
  import Polianka.TestWait, only: [until: 1]

  alias Polianka.EdgeLink.{CmdLog, Core}
  alias Polianka.Records.{Requests, Shadow, Switch}
  alias Polianka.Records.Requests.Fill

  @edge "e1"

  defmodule FailRecords do
    @moduledoc "EventStore proxy: `fail(p, true)` rejects record writes like a busy writer; all else passes."
    use GenServer
    def start_link(real), do: GenServer.start_link(__MODULE__, real)
    def fail(p, on), do: GenServer.call(p, {:__fail, on})
    def init(real), do: {:ok, %{real: real, fail: false}}
    def handle_call({:__fail, on}, _, st), do: {:reply, :ok, %{st | fail: on}}
    def handle_call({:dl, _, msg} = m, f, st), do: handle_call({:__inner, msg, m}, f, st)
    def handle_call({:__inner, {:records, _, _}, _}, _, %{fail: true} = st), do: {:reply, {:error, :timeout}, st}

    # records reads come here as `{:q, sql, _}` (the proxy has no read pool)
    def handle_call({:__inner, {:q, sql, _}, m}, _, %{fail: true} = st) do
      if sql =~ "FROM records", do: {:reply, {:error, :timeout}, st}, else: {:reply, forward(m, st), st}
    end

    def handle_call({:__inner, _, m}, _, st), do: {:reply, forward(m, st), st}
    def handle_call(msg, _, st), do: {:reply, forward(msg, st), st}
    defp forward(m, st), do: GenServer.call(st.real, m, 15_000)
  end

  setup do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    s = start_store(:event_store)
    Shadow.reset("adhoc", Fill.topic(@edge))
    %{s: s}
  end

  defp core(store) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"core_cmd_rec_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: name, store: store}, id: name)
    name
  end

  defp new!(s), do: {:ok, _} = Switch.set(s, "hub", "adhoc", Fill.topic(@edge), "new")

  defp result(core, id, status \\ "applied"),
    do: send(Process.whereis(core), {:cmd_results, [%{"cmd_id" => id, "status" => status, "result" => %{"n" => 1}}]})

  defp subscribe(id), do: Phoenix.PubSub.subscribe(Polianka.PubSub, "cmd:" <> id)

  defp rollback! do
    Application.put_env(:polianka, :records_rollback, true)
    on_exit(fn -> Application.delete_env(:polianka, :records_rollback) end)
  end

  test "old: a command writes no request record", %{s: s} do
    c = core(s)
    {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    result(c, "k1")
    until(fn -> Core.command_status("k1", c)["status"] == "applied" end)
    assert Requests.get(s, "adhoc", "k1") == nil
  end

  test "new: a command is also a request, its edge result closes it once", %{s: s} do
    new!(s)
    c = core(s)
    subscribe("k1")
    {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    r = Requests.get(s, "adhoc", "k1")
    assert r.owner == "machine:e1" and r.state == "new" and r.data["cmd"] == %{"op" => "x"}
    assert r.data["via"] == "cmd_log"

    result(c, "k1")
    assert_receive {:command_result, "k1", %{"status" => "applied"}}, 2_000
    assert %{state: "done", data: %{"result" => %{"n" => 1}}} = Requests.get(s, "adhoc", "k1")
  end

  test "new: an answer the records already hold is not broadcast again (issue 3)", %{s: s} do
    new!(s)
    c = core(s)
    {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    {:ok, _} = Fill.result(s, @edge, "k1", "applied", %{"n" => 1})
    subscribe("k1")
    result(c, "k1")
    until(fn -> Core.command_status("k1", c)["status"] == "applied" end)
    refute_receive {:command_result, "k1", _}, 200
  end

  test "new: the first load fills the open commands of the log", %{s: s} do
    {:ok, _} =
      CmdLog.create(s, %{
        "edge" => @edge,
        "id" => "old1",
        "cmd" => %{"op" => "y"},
        "created_ms" => 1,
        "expires_at" => 9_999_999_999_999,
        "status" => "pending"
      })

    new!(s)
    c = core(s)
    {:ok, "pending"} = Core.command(@edge, "k2", %{"op" => "x"}, 60_000, c)
    assert %{state: "new", data: %{"cmd" => %{"op" => "y"}}} = Requests.get(s, "adhoc", "old1")
    assert Core.command_status("old1", c)["status"] == "pending"
  end

  test "new: a switch flipped while loaded still records the result", %{s: s} do
    c = core(s)
    {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    new!(s)
    subscribe("k1")
    result(c, "k1")
    assert_receive {:command_result, "k1", %{"status" => "applied"}}, 2_000
    assert %{state: "done"} = Requests.get(s, "adhoc", "k1")
  end

  test "new: a failed record write falls back to the old path", %{s: s} do
    new!(s)
    {:ok, p} = FailRecords.start_link(s)
    :ok = FailRecords.fail(p, true)
    c = core(p)
    subscribe("k1")
    assert {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    assert Requests.get(s, "adhoc", "k1") == nil
    assert {:ok, %{"k1" => %{"status" => "pending"}}} = CmdLog.load(s, @edge)
    result(c, "k1")
    assert_receive {:command_result, "k1", %{"status" => "applied"}}, 2_000
  end

  test "a failed switch read is old: the command and its result go the log way", %{s: s} do
    {:ok, p} = FailRecords.start_link(s)
    c = core(p)
    :ok = FailRecords.fail(p, true)
    subscribe("k1")
    assert {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    result(c, "k1")
    assert_receive {:command_result, "k1", %{"status" => "applied"}}, 2_000
    assert Process.alive?(Process.whereis(c))
  end

  test "shadow: load compares the log with the records", %{s: s} do
    {:ok, _} =
      CmdLog.create(s, %{
        "edge" => @edge,
        "id" => "old1",
        "cmd" => %{},
        "created_ms" => 1,
        "expires_at" => 9_999_999_999_999,
        "status" => "pending"
      })

    {:ok, _} = Switch.set(s, "hub", "adhoc", Fill.topic(@edge), "shadow")
    c = core(s)
    {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    assert %{differ: 1} = Shadow.report("adhoc", Fill.topic(@edge))
    assert Requests.get(s, "adhoc", "k1") == nil
  end

  test "rollback: load takes the old queue with record results applied", %{s: s} do
    new!(s)
    c = core(s)
    {:ok, "pending"} = Core.command(@edge, "k1", %{"op" => "x"}, 60_000, c)
    {:ok, _} = Fill.result(s, @edge, "k1", "applied", %{"n" => 1})
    stop_supervised!(c)

    rollback!()
    c2 = core(s)
    {:ok, _} = Core.command(@edge, "k2", %{"op" => "x"}, 60_000, c2)
    assert %{"status" => "applied", "result" => %{"n" => 1}} = Core.command_status("k1", c2)
    assert Requests.get(s, "adhoc", "k2") == nil
  end
end
