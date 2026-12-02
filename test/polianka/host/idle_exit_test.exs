defmodule Polianka.Host.IdleExitTest do
  use ExUnit.Case, async: true
  alias Polianka.Host.IdleExit

  # a fake clock and counts in an Agent; ticks are sent by hand (tick_ms is huge)
  setup do
    {:ok, a} = Agent.start_link(fn -> %{now: 0, linked: 0, live: 0} end)
    test = self()

    start = fn opts ->
      opts =
        [
          name: nil,
          idle_ms: 1_000,
          grace_ms: 5_000,
          tick_ms: 3_600_000,
          now: fn -> Agent.get(a, & &1.now) end,
          linked: fn -> Agent.get(a, & &1.linked) end,
          live: fn -> Agent.get(a, & &1.live) end,
          stop: fn -> send(test, :stopped) end
        ]
        |> Keyword.merge(opts)

      {:ok, pid} = GenServer.start_link(IdleExit, opts)
      pid
    end

    set = fn kv -> Agent.update(a, &Map.merge(&1, Map.new(kv))) end
    %{start: start, set: set}
  end

  defp tick(pid, set, kv) do
    set.(kv)
    send(pid, :tick)
    :sys.get_state(pid)
  end

  test "stops once idle for idle_ms after the grace, and only once", %{start: start, set: set} do
    pid = start.([])
    tick(pid, set, now: 5_000)
    refute_received :stopped
    tick(pid, set, now: 5_999)
    refute_received :stopped
    assert %{stopped: true} = tick(pid, set, now: 6_000)
    assert_received :stopped
    tick(pid, set, now: 9_000)
    refute_received :stopped
  end

  test "never stops during the boot grace", %{start: start, set: set} do
    pid = start.([])
    for t <- [0, 1_000, 2_000, 4_999], do: tick(pid, set, now: t)
    refute_received :stopped
    tick(pid, set, now: 5_000)
    assert_received :stopped
  end

  test "never stops while a jcode is linked or a session is live", %{start: start, set: set} do
    pid = start.([])
    for t <- [6_000, 8_000, 20_000], do: tick(pid, set, now: t, linked: 1)
    refute_received :stopped
    for t <- [21_000, 30_000], do: tick(pid, set, now: t, linked: 0, live: 2)
    refute_received :stopped
  end

  test "work that reappears resets the idle clock", %{start: start, set: set} do
    pid = start.([])
    tick(pid, set, now: 6_000)
    tick(pid, set, now: 6_500, live: 1)
    tick(pid, set, now: 6_900, live: 0)
    tick(pid, set, now: 7_800)
    refute_received :stopped
    tick(pid, set, now: 7_900)
    assert_received :stopped
  end

  test "a crashing probe counts as work", %{start: start, set: set} do
    pid = start.(linked: fn -> raise "boom" end)
    tick(pid, set, now: 10_000)
    tick(pid, set, now: 20_000)
    refute_received :stopped
  end

  test "a live probe that exits (runtime down) counts as work", %{start: start, set: set} do
    pid = start.(live: fn -> exit({:noproc, {GenServer, :call, [Polianka.Edge.Runtime]}}) end)
    tick(pid, set, now: 10_000)
    tick(pid, set, now: 20_000)
    refute_received :stopped
  end

  test "the default probes raise or exit instead of reading idle when their processes are gone" do
    if Process.whereis(Polianka.Host.Registry) == nil,
      do: assert_raise(RuntimeError, fn -> IdleExit.linked_count() end)
  end

  test "defaults are external captures and idle_ms comes from config" do
    Polianka.Config.put_test(:host_idle_ms, 4_321)
    {:ok, st} = IdleExit.init([])
    assert st.idle_ms == 4_321 and st.grace_ms == 120_000 and st.tick_ms == 10_000

    for k <- [:stop, :linked, :live, :now],
        do: assert(Function.info(st[k], :type) == {:type, :external})
  end

  test "the edge tree has it only with host_node on" do
    ids = fn ->
      {:ok, {_flags, specs}} = Polianka.Edge.Supervisor.init(edge: true)
      Enum.map(specs, & &1.id)
    end

    Polianka.Config.put_test(:host_node, false)
    off = ids.()
    refute IdleExit in off
    Polianka.Config.put_test(:host_node, true)
    on = ids.()
    assert List.delete(on, IdleExit) == off
  end
end
