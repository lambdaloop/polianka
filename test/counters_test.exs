defmodule Polianka.CountersTest do
  use ExUnit.Case, async: false
  alias Polianka.Counters

  setup do
    Counters.reset()
    on_exit(fn -> Counters.reset() end)
  end

  test "a fallback is counted through telemetry and shows in the report" do
    Counters.fallback(:test_site, :boom)
    Counters.fallback(:test_site, :boom2)
    Counters.crash(:other_site, {:error, "x"})
    assert Counters.count(:test_site) == 2

    assert %{"fallback:test_site" => %{"count" => 2, "last" => ":boom2"}, "crash:other_site" => %{"count" => 1}} =
             Counters.report()
  end

  test "telemetry events from outside the module are counted too" do
    Counters.ensure()
    :telemetry.execute([:polianka, :crash], %{count: 1}, %{site: :direct, reason: :x})
    assert Counters.count(:direct) == 1
  end

  test "health report carries counters and an alert past the threshold" do
    for _ <- 1..(Counters.threshold() + 1), do: Counters.fallback(:noisy, :r)
    h = Polianka.Health.report()
    assert h.counters["fallback:noisy"]["count"] == Counters.threshold() + 1
    assert Enum.any?(h.warnings, &(&1.warning =~ "fallbacks at noisy"))
  end

  test "below the threshold there is no alert, and old events fall out of the window" do
    Counters.fallback(:quiet, :r)
    assert Counters.warnings() == []
    for _ <- 1..(Counters.threshold() + 1), do: Counters.fallback(:old, :r)
    assert [_] = Counters.warnings()
    assert Counters.warnings(System.os_time(:second) + Counters.window_s() + 5) == []
  end

  test "a dropped boundary event is counted" do
    Polianka.Boundary.Event.parse_events([%{"type" => "x"}, :junk, 42])
    assert Counters.count(:boundary_event_dropped) == 1
  end

  test "the status page renders the counters" do
    Counters.fallback(:status_site, :r)
    html = Polianka.Health.report().counters |> PoliankaWeb.StatusController.inspect_v()
    assert html =~ "fallback:status_site"
  end
end
