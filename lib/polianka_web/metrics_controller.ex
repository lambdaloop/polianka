defmodule PoliankaWeb.MetricsController do
  @moduledoc "GET /metrics: Prometheus text format (hub /metrics parity, row 139). Session-authed like the TS hub."
  use Phoenix.Controller, formats: []
  import Plug.Conn

  def index(conn, _) do
    conn |> put_resp_content_type("text/plain; version=0.0.4") |> send_resp(200, text())
  end

  @doc "The metric lines (pure enough to unit-test)."
  def text do
    topics = Registry.select(Polianka.Registry, [{{{:topic, :"$1"}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    online = Enum.count(topics, fn {_, pid} -> connected?(pid) end)
    mem = :erlang.memory()

    lines =
      [
        {"polianka_topics_running", length(topics)},
        {"polianka_topics_online", online},
        {"polianka_beam_processes", :erlang.system_info(:process_count)},
        {"polianka_beam_run_queue", :erlang.statistics(:run_queue)},
        {"polianka_beam_memory_bytes", mem[:total]},
        {"polianka_beam_memory_processes_bytes", mem[:processes]},
        {"polianka_beam_memory_binary_bytes", mem[:binary]},
        {"polianka_beam_memory_ets_bytes", mem[:ets]},
        {"polianka_beam_uptime_seconds", div(elem(:erlang.statistics(:wall_clock), 0), 1000)},
        {"polianka_web_logins_failed_recent", PoliankaWeb.Account.failed_count()}
      ]

    Enum.map_join(lines, "", fn {k, v} -> "#{k} #{v}\n" end)
  end

  defp connected?(pid) do
    match?({:ok, %{connected: true}}, GenServer.call(pid, :info, 200))
  catch
    :exit, _ -> false
  end
end
