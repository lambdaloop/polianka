defmodule Polianka.EventStoreWatchPublishTest do
  @moduledoc "B135: a healthy store does not replace the :persistent_term every probe."
  use ExUnit.Case, async: false
  alias Polianka.EventStore.Watch

  setup do
    on_exit(fn -> :persistent_term.erase({Watch, :state}) end)
    :ok
  end

  test "healthy probes republish rarely, a miss or a recovery publishes at once" do
    {:ok, pid} = Watch.start_link(store: :no_such_store, every_ms: 600_000, timeout_ms: 100, name: :watch_publish_test)
    Process.unlink(pid)

    # the start-up probe misses (no such store): wait for that first so it cannot interleave
    Polianka.TestWait.until(fn -> Watch.state().misses == 1 end)
    send(pid, {:probed, {:ok, []}, 5})
    :sys.get_state(pid)
    assert %{latency_ms: 5, wedged: false} = Watch.state()

    send(pid, {:probed, {:ok, []}, 9})
    :sys.get_state(pid)
    assert %{latency_ms: 5} = Watch.state()

    send(pid, {:probed, {:error, :timeout}, 100})
    send(pid, {:probed, {:error, :timeout}, 100})
    :sys.get_state(pid)
    assert %{wedged: true} = Watch.state()

    send(pid, {:probed, {:ok, []}, 7})
    :sys.get_state(pid)
    assert %{wedged: false, latency_ms: 7} = Watch.state()
    GenServer.stop(pid)
  end
end
