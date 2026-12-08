defmodule Polianka.Upgrade.OldStatesTest do
  @moduledoc "code_change from state terms saved in test/upgrade/states (the shape of the previous version)."
  use ExUnit.Case, async: false
  @moduletag :upgrade
  alias Polianka.Watches.Hub

  defp state(name), do: Path.join([__DIR__, "states", name]) |> Code.eval_file() |> elem(0)

  test "Hub: old state gains the new fields and the live Hub keeps answering" do
    {:ok, st} = Hub.code_change(1, state("hub_v1.term"), [])
    assert st.name == :old_hub and is_map(st.restarts)

    pid =
      start_supervised!(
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
    assert st.vsn == 6 and st.seq == 3
    for k <- [:ts_host, :conn, :hello, :ext_offline], do: refute(Map.has_key?(st, k))
  end

  test "Edge.Runtime: the old single-process state maps onto the node processes" do
    m = Polianka.Edge.Node.migrate_old_state(state("edge_runtime_v2.term"))
    assert is_map(m.rows) and is_map(m.autonomy) and is_map(m.topics)
    st = Polianka.Edge.TopicEdge.State.migrate(state("edge_runtime_v2.term"))
    for k <- [:hosts, :host_fails, :autonomy], do: assert(Map.fetch!(st, k) == %{})
    for k <- [:runtimes, :locks], do: refute(Map.has_key?(st, k))
  end

  test "Session.Server: v3, v4, v5, v6 and v1 states all come out as a v8 Data" do
    alias Polianka.Session.Server.Data

    for old <- [
          %Data{id: "s1", vsn: 3},
          %Data{id: "s1", vsn: 4},
          %Data{id: "s1", vsn: 5},
          %Data{id: "s1", vsn: 6},
          %{id: "s1", status: :idle}
        ] do
      assert {:ok, :idle, %Data{vsn: 8}} = Polianka.Session.Server.code_change(1, :idle, old, [])
    end
  end

  test "Session.Server: a v6 state that carried ad-hoc keys keeps them as declared fields" do
    alias Polianka.Session.Server.Data

    old =
      %Data{id: "s1", vsn: 6}
      |> Map.from_struct()
      |> Map.merge(%{
        steers: [{"c1", "x"}],
        inflight: [%{"cmd_id" => "c"}],
        seen_cmds: ["c"],
        foreign_turn: true,
        junk: 1
      })
      |> Map.put(:__struct__, Data)

    assert {:ok, :idle, %Data{vsn: 8} = d} = Polianka.Session.Server.code_change(1, :idle, old, [])

    assert d.steers == [{"c1", "x"}] and d.inflight == [%{"cmd_id" => "c"}] and d.seen_cmds == ["c"] and
             d.foreign_turn == true

    assert d.committed_seq == :none and d.turn_seq == 0
    refute Map.has_key?(d, :junk)
  end

  test "Root.Server: the captured v2 release state gains vsn 3 and the stale probe fields, a v1 map gains :held" do
    # the term is loaded into today's struct, so drop the fields a v2 process did not have
    cur = state("root_server_v2.term") |> Map.drop([:stale_probe, :stale_at])

    assert {:ok, %Polianka.Root.Server.State{vsn: 3, stale_probe: nil, stale_at: 0} = st} =
             Polianka.Root.Server.code_change(2, cur, [])

    assert st == struct(Polianka.Root.Server.State, Map.from_struct(cur) |> Map.put(:vsn, 3))

    {:ok, st1} =
      Polianka.Root.Server.code_change(1, cur |> Map.from_struct() |> Map.drop([:held, :vsn]) |> Map.put(:vsn, 1), [])

    assert %Polianka.Root.Server.State{vsn: 3, held: []} = st1
  end

  test "Actions.Server: the captured release state keeps every key, a bare state gains the defaults" do
    cur = state("actions_server_v2.term")
    assert {:ok, st} = Polianka.Actions.Server.code_change(2, cur, [])
    for k <- Map.keys(cur) -- [:deps], do: assert(Map.fetch!(st, k) == cur[k])
    assert {:ok, bare} = Polianka.Actions.Server.code_change(1, %{deps: cur.deps}, [])
    for k <- [:runs, :queued, :cards, :tasks, :held], do: assert(Map.has_key?(bare, k))
  end

  test "TopicLink.Hub v1: the state gains fwd, refused and healed, a conn without caps gets none, the table exists" do
    alias Polianka.TopicLink.{Forward, Hub}
    {:ok, st} = Hub.code_change(1, state("topic_link_hub_v1.term"), [])
    assert %{fwd: %{}, refused: %{}, healed: %{}} = st
    assert st.conns["t_old"].caps == [] and st.conns["t_old"].home == "ws1" and st.down["t_down"].since == 2
    assert :ets.whereis(Forward.table()) != :undefined
    assert {:ok, ^st} = Hub.code_change(2, st, [])
  end

  test "TopicLink.Hub v1: the live hub keeps answering after the hot load, and an old conn takes the legacy write" do
    alias Polianka.TopicLink.Hub
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"old_link_hub_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Hub, [name: name]})
    old = Map.drop(:sys.get_state(pid), [:fwd, :refused, :healed])
    :ok = :sys.suspend(pid)
    :sys.replace_state(pid, fn _ -> state("topic_link_hub_v1.term") |> Map.put(:store, old.store) end)
    :ok = :sys.change_code(pid, Hub, 1, [])
    :ok = :sys.resume(pid)

    assert %{"t_down" => %{up: false}} = Hub.links(name)
    assert Hub.forward(name, "t_old", [%{"id" => "e1"}], 1_000) == :no_cap
    assert Process.alive?(pid)
  end
end
