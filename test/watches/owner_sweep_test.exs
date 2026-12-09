defmodule Polianka.Watches.OwnerSweepTest do
  use ExUnit.Case, async: false

  alias Polianka.Watches.Hub.OwnerSweep

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :ok
  end

  @interval 60_000

  defp arm(owner, pid, spec \\ %{}) do
    %{owner: owner, pid: pid, name: "n", due: nil, w: %{"owner" => owner, "spec" => spec}}
  end

  defp hub(armed, read, opts \\ []) do
    %{
      cfg: %{now: fn -> 1_000_000 end, owner_state: read, owner_sweep_ms: @interval},
      armed: armed,
      owner_swept_at: Keyword.get(opts, :swept_at, 0)
    }
  end

  test "a completed owner ends its watches at once, a keep watch stays" do
    armed = %{"w1" => arm("s1", self()), "w2" => arm("s1", self(), %{"on_owner_end" => "keep"})}
    st = hub(armed, fn "s1" -> :completed end) |> OwnerSweep.maybe_start()
    assert st.owner_inflight
    assert_receive {:owner_states, states}
    assert states == %{"s1" => :completed}

    st = OwnerSweep.result(st, states)
    assert_receive {:"$gen_cast", {:owner_ended, "completed"}}
    refute_receive {:"$gen_cast", _}, 50
    refute st.owner_inflight
  end

  test "a stopped owner ends its watches with the stopped reason" do
    st = hub(%{"w1" => arm("s1", self())}, fn _ -> :ended end) |> OwnerSweep.maybe_start()
    assert_receive {:owner_states, states}
    OwnerSweep.result(st, states)
    assert_receive {:"$gen_cast", {:owner_ended, "stopped"}}
  end

  test "a live owner, including one paused on a watch, keeps its watches" do
    st = hub(%{"w1" => arm("s1", self())}, fn _ -> :live end) |> OwnerSweep.maybe_start()
    assert_receive {:owner_states, states}
    st = OwnerSweep.result(st, states)
    refute_receive {:"$gen_cast", _}, 50
    assert st.owner_gone == %{}
  end

  test "a gone owner ends its watches only after ten sweeps in a row" do
    st = hub(%{"w1" => arm("s1", self())}, fn _ -> :gone end)
    st = Enum.reduce(1..9, st, fn _, st -> OwnerSweep.result(st, %{"s1" => :gone}) end)
    refute_receive {:"$gen_cast", _}, 50
    assert st.owner_gone == %{"s1" => 9}

    st = OwnerSweep.result(st, %{"s1" => :gone})
    assert_receive {:"$gen_cast", {:owner_ended, "is gone"}}
    assert st.owner_gone == %{}
  end

  test "a live sweep between gone sweeps resets the count" do
    st = hub(%{"w1" => arm("s1", self())}, fn _ -> :gone end)
    st = Enum.reduce(1..5, st, fn _, st -> OwnerSweep.result(st, %{"s1" => :gone}) end)
    st = OwnerSweep.result(st, %{"s1" => :live})
    st = Enum.reduce(1..9, st, fn _, st -> OwnerSweep.result(st, %{"s1" => :gone}) end)
    refute_receive {:"$gen_cast", _}, 50
    assert st.owner_gone == %{"s1" => 9}
  end

  test "a failing owner read counts as live, so no watch is ended" do
    st = hub(%{"w1" => arm("s1", self())}, fn _ -> raise "runtime down" end) |> OwnerSweep.maybe_start()
    assert_receive {:owner_states, states}
    assert states == %{"s1" => :live}
    OwnerSweep.result(st, states)
    refute_receive {:"$gen_cast", _}, 50
  end

  test "no sweep runs before the interval has passed" do
    st = hub(%{"w1" => arm("s1", self())}, fn _ -> :completed end, swept_at: 1_000_000 - 1_000)
    st = OwnerSweep.maybe_start(st)
    refute Map.get(st, :owner_inflight, false)
    refute_receive {:owner_states, _}, 50
  end

  test "without an owner read in the config the sweep is off" do
    st = %{cfg: %{now: fn -> 1_000_000 end}, armed: %{"w1" => arm("s1", self())}}
    assert OwnerSweep.maybe_start(st) == st
  end

  test "a sweep with no armed owners sends nothing" do
    st = hub(%{}, fn _ -> :completed end) |> OwnerSweep.maybe_start()
    refute Map.get(st, :owner_inflight, false)
    refute_receive {:owner_states, _}, 50
  end
end
