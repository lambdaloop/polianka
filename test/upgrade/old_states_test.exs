defmodule Polianka.Upgrade.OldStatesTest do
  @moduledoc "code_change from state terms saved in test/upgrade/states (the shape of the previous version)."
  use ExUnit.Case, async: false
  @moduletag :upgrade

  defp state(name), do: Path.join([__DIR__, "states", name]) |> Code.eval_file() |> elem(0)

  test "Hub: old state gains the new fields and the live Hub keeps answering" do
    {:ok, st} = Polianka.Watches.Hub.code_change(1, state("hub_v1.term"), [])
    assert st.name == :old_hub and is_map(st.restarts)
    pid = start_supervised!(
      {Polianka.Watches.Hub, [cfg: %{tick_ms: 60_000, now: &Polianka.Watches.now_ms/0}, dsup: self()]}
    )
    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, Polianka.Watches.Hub, 1, [])
    :ok = :sys.resume(pid)
    assert is_map(:sys.get_state(pid)) and Process.alive?(pid)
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

  test "Edge.Runtime: old state gains the maps added since" do
    {:ok, st} = Polianka.Edge.Runtime.code_change(2, state("edge_runtime_v2.term"), [])
    for k <- [:hosts, :host_fails, :autonomy], do: assert(st[k] == %{})
    for k <- [:runtimes, :locks], do: refute(Map.has_key?(st, k))
  end

  test "Session.Server: v3, v4, v5 and v1 states all come out as a v6 Data" do
    alias Polianka.Session.Server.Data
    for old <- [%Data{vsn: 3}, %Data{vsn: 4}, %Data{vsn: 5}, %{id: "s1", status: :idle}] do
      assert {:ok, :idle, %Data{vsn: 6}} = Polianka.Session.Server.code_change(1, :idle, old, [])
    end
  end
end
