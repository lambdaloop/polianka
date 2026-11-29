defmodule Polianka.Watches.PausedOverdueTest do
  @moduledoc """
  A watch paused with its archived topic beats with its old next_at and no check follows, so the
  hub's overdue sweep killed it and the restart gave up, which removed the watch.
  """
  use ExUnit.Case, async: true
  alias Polianka.Watches.Hub.Armed

  defp armed(pid), do: %{armed: %{"w1" => %{name: "job", owner: "s1", pid: pid, w: nil, due: nil}}}

  defp watch(extra) do
    Map.merge(
      %{
        "id" => "w1",
        "owner" => "s1",
        "state" => "armed",
        "spec" => %{"every" => 60, "timeout" => 120},
        "checks" => %{"next_at" => 1_000}
      },
      extra
    )
  end

  defp idle, do: spawn(fn -> Process.sleep(:infinity) end)

  test "a nil paused_by does not count as paused" do
    pid = idle()
    st = Armed.beat(armed(pid), pid, watch(%{"paused_by" => nil}))
    assert is_integer(st.armed["w1"].due)
  end

  test "a paused watch has no deadline and survives the sweep" do
    pid = idle()
    st = Armed.beat(armed(pid), pid, watch(%{"paused_by" => "topic_archived"}))
    assert st.armed["w1"].due == nil

    st = Armed.sweep_overdue(st, System.system_time(:millisecond) + 86_400_000)
    assert Process.alive?(pid)
    refute Map.get(st.armed["w1"], :killing, false)
  end

  test "an armed watch that stopped checking is still killed (control)" do
    pid = idle()
    ref = Process.monitor(pid)
    st = Armed.beat(armed(pid), pid, watch(%{}))
    assert is_integer(st.armed["w1"].due)

    st = Armed.sweep_overdue(st, System.system_time(:millisecond))
    assert st.armed["w1"].killing
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end
end
