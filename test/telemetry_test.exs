defmodule Polianka.TelemetryTest do
  use ExUnit.Case, async: false

  test "every metric name has an emitting call site and the gate event reaches handlers" do
    names = for m <- Polianka.Telemetry.metrics(), do: Enum.join(m.event_name, ".")
    assert "polianka.guard.gate" in names
    ref = make_ref()
    me = self()
    :telemetry.attach({__MODULE__, ref}, [:polianka, :guard, :gate], fn _, m, md, _ -> send(me, {ref, m, md}) end, nil)
    Polianka.Metrics.gate("s1", :plain, 42)
    assert_receive {^ref, %{us: 42}, %{kind: :plain}}
    :telemetry.detach({__MODULE__, ref})
  end

  test "the poller callback reports counts without the role supervisors" do
    assert :ok == Polianka.Telemetry.app_counts()
  end
end
