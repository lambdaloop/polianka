defmodule Polianka.Health.SamplerTest do
  use ExUnit.Case, async: false
  alias Polianka.Health.Sampler

  test "a process with 1000 queued messages shows in the row and raises the alarm" do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    for i <- 1..1000, do: send(pid, i)
    {:ok, s} = Sampler.start_link(name: :sampler_t, interval_ms: 20, window_ms: 60, extra: [{:flooded, pid}])
    Process.sleep(200)
    row = Enum.find(Sampler.report(), &(&1.name == ":flooded"))
    assert row.queue == 1000 and row.memory > 0 and row.reductions >= 0

    assert [%{topic: nil, warning: w}] =
             Enum.filter(Sampler.warnings(Sampler.report(), 60), &String.contains?(&1.warning, "flooded"))

    assert w =~ "mailbox 1000"
    GenServer.stop(s)
    :persistent_term.erase({Sampler, :rows})
  end

  test "a short spike does not alarm" do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    for i <- 1..10, do: send(pid, i)
    {rows, over} = Sampler.sample([{:x, pid}], %{}, 0, 500)
    assert over == %{} and Sampler.warnings(rows, 0) == []
    Process.exit(pid, :kill)
  end
end
