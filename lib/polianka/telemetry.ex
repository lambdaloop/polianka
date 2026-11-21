defmodule Polianka.Telemetry do
  @moduledoc """
  Telemetry supervisor (spec §4.1 phase 4): a poller for VM and app gauges and the
  metric definitions LiveDashboard shows. Every metric here maps to a
  `:telemetry.execute/3` call site in the app.
  """
  use Supervisor
  import Telemetry.Metrics

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [{:telemetry_poller, measurements: periodic(), period: 10_000, name: :polianka_poller}]
    Supervisor.init(children, strategy: :one_for_one)
  end

  def metrics do
    [
      # VM
      last_value("vm.memory.total", unit: {:byte, :megabyte}),
      last_value("vm.total_run_queue_lengths.total"),
      last_value("vm.system_counts.process_count"),
      # app gauges (poller)
      last_value("polianka.sessions.count"),
      last_value("polianka.topics.count"),
      # guard gate latency, the turn-path number (§12 step 1)
      summary("polianka.guard.gate.us", tags: [:kind], unit: {:microsecond, :millisecond}),
      counter("polianka.session.event.count", tags: [:what]),
      # store group commit and git subprocesses
      summary("polianka.store.commit.us", unit: {:microsecond, :millisecond}),
      summary("polianka.store.commit.reqs"),
      summary("polianka.git.ms", tags: [:cmd, :status]),
      # web
      summary("phoenix.endpoint.stop.duration", unit: {:native, :millisecond}),
      summary("phoenix.router_dispatch.stop.duration", tags: [:route], unit: {:native, :millisecond}),
      summary("phoenix.live_view.handle_event.stop.duration", tags: [:event], unit: {:native, :millisecond})
    ]
  end

  defp periodic, do: [{__MODULE__, :app_counts, []}]

  @doc false
  def app_counts do
    :telemetry.execute([:polianka, :sessions], %{count: count(Polianka.Sessions)}, %{})
    :telemetry.execute([:polianka, :topics], %{count: count(Polianka.Topics)}, %{})
  end

  defp count(sup) do
    case Process.whereis(sup) do
      nil -> 0
      _ -> DynamicSupervisor.count_children(sup).active
    end
  catch
    _, _ -> 0
  end
end
