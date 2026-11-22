defmodule PoliankaWeb.ExtAdmissionTest do
  use ExUnit.Case, async: true
  alias Polianka.Admission

  setup do
    {:ok, adm} = GenServer.start_link(Admission, [max: 2, queue: 32, cool_min: 5_000, cool_max: 30_000])
    %{adm: adm}
  end

  test "20 simultaneous hellos: at most 2 run at once, all complete", %{adm: adm} do
    me = self()
    {:ok, gauge} = Agent.start_link(fn -> {0, 0} end)

    tasks =
      for i <- 1..20 do
        Task.async(fn ->
          Admission.run("t_#{i}", fn ->
            Agent.update(gauge, fn {cur, mx} -> {cur + 1, max(mx, cur + 1)} end)
            send(me, {:running, i, self()})
            receive do: (:go -> :ok)
            Agent.update(gauge, fn {cur, mx} -> {cur - 1, mx} end)
            i
          end, server: adm)
        end)
      end

    # release holders one at a time as they report in
    for _ <- 1..20 do
      assert_receive {:running, _, pid}, 5_000
      assert %{running: r} = Admission.stats(adm)
      assert r <= 2
      send(pid, :go)
    end

    results = Enum.map(tasks, &Task.await/1)
    assert Enum.sort(for {:ok, i} <- results, do: i) == Enum.to_list(1..20)
    assert {0, 2} = Agent.get(gauge, & &1)
  end

  test "beyond the bounded queue hellos are refused with a jittered retry", %{} do
    {:ok, adm} = GenServer.start_link(Admission, max: 1, queue: 1)
    me = self()
    hold = fn -> send(me, {:in, self()}); receive do: (:go -> :ok) end
    t1 = Task.async(fn -> Admission.run("a", hold, server: adm) end)
    assert_receive {:in, p1}
    t2 = Task.async(fn -> Admission.run("b", hold, server: adm) end)
    wait_until(fn -> Admission.stats(adm).waiting == 1 end)
    assert {:error, :busy, ms} = Admission.run("c", fn -> :never end, server: adm)
    assert ms in 1_000..5_000
    send(p1, :go)
    assert_receive {:in, p2}
    send(p2, :go)
    assert {:ok, :ok} = Task.await(t1)
    assert {:ok, :ok} = Task.await(t2)
  end

  test "a crashed holder frees its slot", %{adm: adm} do
    {pid, ref} = spawn_monitor(fn -> Admission.run("x", fn -> exit(:boom) end, server: adm) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :boom}
    wait_until(fn -> Admission.stats(adm).running == 0 end)
    assert {:ok, 1} = Admission.run("y", fn -> 1 end, server: adm)
  end

  test "a store timeout cools the topic down 5-30 s with growing backoff", %{adm: adm} do
    ms = for _ <- 1..6, do: Admission.cooldown("t_slow", server: adm)
    assert Enum.all?(ms, &(&1 in 5_000..30_000))
    assert List.last(ms) >= 15_000
    assert {:error, :cooldown, left} = Admission.run("t_slow", fn -> :x end, server: adm)
    assert left in 1..30_000
    # other topics are unaffected; clear lifts it
    assert {:ok, :x} = Admission.run("t_other", fn -> :x end, server: adm)
    Admission.clear("t_slow", server: adm)
    assert {:ok, :x} = Admission.run("t_slow", fn -> :x end, server: adm)
  end

  defp wait_until(f, n \\ 500) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("condition not reached")
      true -> :erlang.yield(); Process.sleep(1); wait_until(f, n - 1)
    end
  end
end
