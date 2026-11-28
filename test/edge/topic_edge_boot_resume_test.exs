defmodule Polianka.Edge.TopicEdgeBootResumeTest do
  @moduledoc "A topic edge that crashes while its boot is under way boots again on its own (a bounded number of times)."
  use ExUnit.Case, async: true
  alias Polianka.Edge.{Router, Runtime, TopicEdge}
  alias Polianka.Edge.Runtime.Mirror

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"tebr_node_#{System.unique_integer([:positive])}"
    opts = [name: name, root: dir, edge: "e1", boot: true, hosts: false, watch_rows: false, root_watch_ms: 0]
    start_supervised!({Runtime, opts}, id: name)
    {:ok, rt: name, tab: Mirror.mirror_table(Router.inst(name))}
  end

  # an edge that is mid-boot: a root still "starting" keeps `boot_children/1` waiting
  defp stalled_edge(rt, topic) do
    assert {:ok, _} = TopicEdge.run_in(rt, topic, fn -> :up end)
    pid = TopicEdge.whereis(rt, topic)

    :sys.replace_state(pid, fn st ->
      %{st | booted: false, io: Map.put(st.io, {:root, "stuck"}, :starting)}
    end)

    pid
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
  end

  defp restarted(rt, topic, old) do
    Polianka.TestWait.until(fn -> (p = TopicEdge.whereis(rt, topic)) && p != old && Process.alive?(p) end, 5_000)
  end

  test "an edge killed before its boot settled boots again and settles", %{rt: rt, tab: tab} do
    topic = "br-#{System.unique_integer([:positive])}"
    pid = stalled_edge(rt, topic)
    Mirror.mput(tab, {:booted, topic}, false)
    Mirror.mput(tab, {:booting, topic}, 1)
    kill(pid)
    assert restarted(rt, topic, pid)
    # the lease lived in the killed edge: its TUI renews it, which lets the boot resume
    Polianka.TestLease.hold(rt, [topic])
    assert Polianka.TestWait.until(fn -> Mirror.mget(tab, {:booted, topic}) == true end, 5_000)
    # the new incarnation counted its start, and a late `await_boot` is answered
    assert Mirror.mget(tab, {:booting, topic}) == 2
    assert :ok = TopicEdge.await_boot(TopicEdge.whereis(rt, topic), 5_000)
  end

  test "a boot that keeps crashing is resumed at most a few times", %{rt: rt, tab: tab} do
    topic = "bc-#{System.unique_integer([:positive])}"
    pid = stalled_edge(rt, topic)
    Mirror.mput(tab, {:booted, topic}, false)
    Mirror.mput(tab, {:booting, topic}, 3)
    kill(pid)
    assert restarted(rt, topic, pid)
    Process.sleep(100)
    # the tries are used up: no further boot start, the topic stays unbooted until someone asks
    assert Mirror.mget(tab, {:booting, topic}) == 3
    refute Mirror.mget(tab, {:booted, topic}) == true
  end

  test "an edge killed after its boot settled does not boot again", %{rt: rt, tab: tab} do
    topic = "bd-#{System.unique_integer([:positive])}"
    assert {:ok, _} = TopicEdge.run_in(rt, topic, fn -> :up end)
    pid = TopicEdge.whereis(rt, topic)
    Mirror.mput(tab, {:booted, topic}, true)
    Mirror.mput(tab, {:booting, topic}, 1)
    kill(pid)
    assert restarted(rt, topic, pid)
    Process.sleep(100)
    assert Mirror.mget(tab, {:booting, topic}) == 1
    assert Mirror.mget(tab, {:booted, topic}) == true
  end
end
