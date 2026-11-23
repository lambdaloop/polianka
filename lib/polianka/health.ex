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
      otp: to_string(:erlang.system_info(:otp_release)),
      warnings: Polianka.Health.Signals.all_warnings()
    }
  end

  defp count(sup) do
    if Process.whereis(sup), do: DynamicSupervisor.count_children(sup).active, else: 0
  end
end

defmodule Polianka.Health.Signals do
  @moduledoc """
  Per-topic health warnings (port of TS hub health.py:52-79): supersede fights, clock skew
  and inbox.triage floods. Callers feed `note_supersede/1` (ext socket 4001 close) and
  `note_event/3` (ingest); `topic_warnings/1` renders the banner lines. Signals live in a
  public ETS table owned by a parked process, so they survive the caller.
  """
  @tab :polianka_health_signals

  def note_supersede(topic, now_s \\ now()), do: push(topic, :supersede, now_s, 600)

  def note_event(topic, ts, type, now_s \\ now()) do
    tab = table()
    with true <- is_binary(ts), {:ok, t, _} <- DateTime.from_iso8601(ts) do
      :ets.insert(tab, {{topic, :skew}, now_s - DateTime.to_unix(t)})
    end
    if type == "inbox.triage", do: push(topic, :triage, now_s, 3600)
    :ok
  end

  def topic_warnings(topic, now_s \\ now()) do
    tab = table()
    fights = Enum.count(get(tab, {topic, :supersede}, []), &(now_s - &1 < 600))
    triage = Enum.count(get(tab, {topic, :triage}, []), &(now_s - &1 < 3600))
    sk = get(tab, {topic, :skew}, nil)
    [fights > 3 &&
       "Two processes are fighting over this topic (connection superseded more than 3 times in 10 min). Check for pi --resume in two terminals.",
     is_integer(sk) and abs(sk) > 120 &&
       "Clock skew: this topic's workstation clock is #{round(abs(sk) / 60)} min #{if sk > 0, do: "behind", else: "ahead"}; ordering uses the hub's receive time.",
     triage > 120 && "The root re-ranked the inbox #{triage} times in the last hour (inbox.triage flood)."]
    |> Enum.filter(&is_binary/1)
  end

  def all_warnings do
    tab = table()
    :ets.select(tab, [{{{:"$1", :_}, :_}, [], [:"$1"]}])
    |> Enum.uniq()
    |> Enum.flat_map(fn t -> Enum.map(topic_warnings(t), &%{topic: t, warning: &1}) end)
  end

  def reset, do: :ets.delete_all_objects(table())

  defp push(topic, key, now_s, keep) do
    tab = table()
    old = get(tab, {topic, key}, [])
    :ets.insert(tab, {{topic, key}, [now_s | Enum.filter(old, &(now_s - &1 < keep))] |> Enum.take(1000)})
    :ok
  end

  defp get(tab, k, d), do: (case :ets.lookup(tab, k) do [{_, v}] -> v; _ -> d end)
  defp now, do: System.os_time(:second)

  defp table do
    case :ets.whereis(@tab) do
      :undefined ->
        me = self()
        pid = spawn(fn ->
          try do
            :ets.new(@tab, [:named_table, :public, :set])
          rescue
            ArgumentError -> :ok
          end
          send(me, {@tab, :ready})
          Process.sleep(:infinity)
        end)
        receive do
          {@tab, :ready} -> :ok
        after
          1000 -> Process.exit(pid, :kill)
        end
        @tab
      _ -> @tab
    end
  end
end
