defmodule Polianka.Tools.DeliverRetryTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Polianka.Tools.Hub.DeliverRetry

  @ctx %{key: "k_retry"}

  # Each call returns the next scripted result; the last one repeats.
  defp scripted(results) do
    {:ok, agent} = Agent.start_link(fn -> results end)

    fn ->
      Agent.get_and_update(agent, fn
        [last] -> {last, [last]}
        [h | t] -> {h, t}
      end)
    end
  end

  defp sleeps(me), do: fn ms -> send(me, {:slept, ms}) end

  test "a message with no host is retried after 30 s and counted delivered once a host takes it" do
    deliver = scripted([{:ok, :queued_no_host}, {:ok, :delivered}])

    assert {:delivered, :delivered} =
             DeliverRetry.run(@ctx, "s1", "follow_up", "hi", deliver: deliver, sleep: sleeps(self()))

    assert_received {:slept, 30_000}
    assert_received {:slept, 60_000}
    refute_received {:slept, _}
  end

  test "after three retries with still no host the message gives up with a warning" do
    deliver = scripted([{:ok, :queued_no_host}])

    log =
      capture_log(fn ->
        assert :gave_up = DeliverRetry.run(@ctx, "s1", "follow_up", "hi", deliver: deliver, sleep: sleeps(self()))
      end)

    assert_received {:slept, 30_000}
    assert_received {:slept, 60_000}
    assert_received {:slept, 120_000}
    refute_received {:slept, _}
    assert log =~ "msg:k_retry not delivered"
  end

  test "a delivery error stops the retries" do
    deliver = scripted([{:error, "host refused"}])

    capture_log(fn ->
      assert {:error, "host refused"} =
               DeliverRetry.run(@ctx, "s1", "follow_up", "hi", deliver: deliver, sleep: sleeps(self()))
    end)

    assert_received {:slept, 30_000}
    refute_received {:slept, _}
  end
end
