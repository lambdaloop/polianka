defmodule Polianka.Upgrade.OldStatesTest do
  @moduledoc "code_change from state terms saved in test/upgrade/states (the shape of the previous version)."
  use ExUnit.Case, async: false
  @moduletag :upgrade
  alias Polianka.Watches.Hub

  defp state(name), do: Path.join([__DIR__, "states", name]) |> Code.eval_file() |> elem(0)

  test "Hub: old state gains the new fields and the live Hub keeps answering" do
    {:ok, st} = Hub.code_change(1, state("hub_v1.term"), [])
    assert st.name == :old_hub and is_map(st.restarts)
    pid = start_supervised!(
      {Polianka.Watches.Hub, [cfg: %{tick_ms: 60_000, now: &Polianka.Watches.now_ms/0}, dsup: self()]}
    )
    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, Polianka.Watches.Hub, 1, [])
    :ok = :sys.resume(pid)
    assert is_map(:sys.get_state(pid)) and Process.alive?(pid)
  end

  test "Hub v2: held, retrying and task wakes are batched again, wakes in the queue keep reporting" do
    {:ok, st} = Hub.code_change(2, state("hub_v2.term"), [])
    for k <- [:pending, :retrying, :tsup], do: refute(Map.has_key?(st, k))
    assert Map.keys(st.wakes) == ["wake:abc"] and st.wakes["wake:abc"].owner == "s4"
    assert Map.keys(st.wake_buf) |> Enum.sort() == ["s1", "s2", "s3"]
    # a held item that is not an outbox row is marked legacy: its projection copy is cleared when it goes out
    assert [%{legacy: true}, %{wid: "o1"}] = st.wake_buf["s1"].items
  end

  test "Queue v1: gains the parked, release and answer memory keys and keeps its items" do
    old = state("queue_v1.term")
    assert {:ok, st} = Polianka.Commands.Queue.code_change(1, %{old | items: [%{id: "c1"}]}, [])
    assert st.released == %{} and st.done == %{} and st.items == [%{id: "c1"}] and st.topic == "t"
  end

  test "Watch: old state gains the new fields" do
    {:ok, st} = Polianka.Watches.Watch.code_change(1, state("watch_v1.term"), [])
    assert %{first: false, waiters: []} = st
  end

  test "Topic.Server: old state reaches the current vsn without the retired fields" do
    {:ok, st} = Polianka.Topic.Server.code_change(0, state("topic_server_v0.term"), [])
    assert st.vsn == 4 and st.seq == 3
    for k <- [:ts_host, :conn, :hello, :ext_offline], do: refute(Map.has_key?(st, k))
  end

  test "Edge.Runtime: the old single-process state maps onto the node processes" do
    m = Polianka.Edge.Node.migrate_old_state(state("edge_runtime_v2.term"))
    assert is_map(m.rows) and is_map(m.autonomy) and is_map(m.topics)
    st = Polianka.Edge.Runtime.State.migrate(state("edge_runtime_v2.term"))
    for k <- [:hosts, :host_fails, :autonomy], do: assert(st[k] == %{})
    for k <- [:runtimes, :locks], do: refute(Map.has_key?(st, k))
  end

  test "Session.Server: v3, v4, v5 and v1 states all come out as a v6 Data" do
    alias Polianka.Session.Server.Data
    for old <- [%Data{vsn: 3}, %Data{vsn: 4}, %Data{vsn: 5}, %{id: "s1", status: :idle}] do
      assert {:ok, :idle, %Data{vsn: 6}} = Polianka.Session.Server.code_change(1, :idle, old, [])
    end
  end

  test "Root.Server: the captured release state upgrades unchanged, a v1 map gains vsn 2 and :held" do
    cur = state("root_server_v2.term")
    assert {:ok, %Polianka.Root.Server.State{vsn: 2} = st} = Polianka.Root.Server.code_change(2, cur, [])
    assert st == cur
    {:ok, st1} = Polianka.Root.Server.code_change(1, cur |> Map.from_struct() |> Map.drop([:held, :vsn]) |> Map.put(:vsn, 1), [])
    assert %Polianka.Root.Server.State{vsn: 2, held: []} = st1
  end

  test "Actions.Server: the captured release state keeps every key, a bare state gains the defaults" do
    cur = state("actions_server_v2.term")
    assert {:ok, st} = Polianka.Actions.Server.code_change(2, cur, [])
    for k <- Map.keys(cur) -- [:deps], do: assert(st[k] == cur[k])
    assert {:ok, bare} = Polianka.Actions.Server.code_change(1, %{deps: cur.deps}, [])
    for k <- [:runs, :queued, :cards, :tasks, :held], do: assert(Map.has_key?(bare, k))
  end

  test "Core.ToolHandler: the captured release state has no code_change to run and its keys are still the ones the module reads" do
    cur = state("core_tool_handler_v1.term")
    assert is_map(cur)
    # `use GenServer` supplies the default code_change/3, which returns the state unchanged
    Code.ensure_loaded!(Polianka.Core.ToolHandler)
    assert function_exported?(Polianka.Core.ToolHandler, :code_change, 3)
    PoliankaWeb.Fixtures.start_core()
    dir = PoliankaWeb.Fixtures.tmp_dir!("old_th")
    {:ok, _} = start_supervised({Polianka.EventStore, path: Path.join(dir, "core.db"), name: :old_th_store, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: :old_th_store)
    pid = start_supervised!({Polianka.Core.ToolHandler, name: :old_th, store: :old_th_store, checkpoint: false})
    live = :sys.get_state(pid)
    assert Enum.sort(Map.keys(live)) == Enum.sort(Map.keys(cur))
  end
end
