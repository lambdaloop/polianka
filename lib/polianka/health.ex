defmodule Polianka.Health do
  @moduledoc "One JSON health report: roles, protocol, uptime, supervisor children."

  def report do
    {up_ms, _} = :erlang.statistics(:wall_clock)
    banner = Polianka.EventStore.banner()
    watch = Polianka.EventStore.Watch.state()
    warm = :persistent_term.get({Polianka.Topic.Warmer, :state}, nil)

    %{
      ok: banner == nil and not watch.wedged,
      store_banner: banner && inspect(banner),
      store: %{wedged: watch.wedged, misses: watch.misses, latency_ms: watch.latency_ms,
        last_ok_at: watch.last_ok_at, writer: watch.writer},
      warming: warm,
      backup: Polianka.BackupStatus.report(),
      spawns_allowed: Polianka.EventStore.spawns_allowed?(),
      app: "polianka-elixir",
      version: to_string(Application.spec(:polianka, :vsn)),
      roles: Application.get_env(:polianka, :roles, []),
      proto: Polianka.Protocol.Generated.proto_version(),
      schema_hash: Polianka.Protocol.Generated.schema_hash(),
      uptime_s: div(up_ms, 1000),
      sessions: DynamicSupervisor.count_children(Polianka.Sessions).active,
      topics: count(Polianka.Topics),
      otp: to_string(:erlang.system_info(:otp_release))
    }
  end

  defp count(sup) do
    if Process.whereis(sup), do: DynamicSupervisor.count_children(sup).active, else: 0
  end
end
