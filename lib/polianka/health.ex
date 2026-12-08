defmodule Polianka.Health do
  @moduledoc "One JSON health report: roles, protocol, uptime, supervisor children."
  alias Polianka.Commands.Stuck
  alias Polianka.Health.{Alive, Sampler}
  alias Polianka.Topic.Lag
  alias Polianka.TopicNode.ReleaseStatus

  def report do
    {up_ms, _} = :erlang.statistics(:wall_clock)
    banner = Polianka.EventStore.banner()
    watch = Polianka.EventStore.Watch.state()
    warm = :persistent_term.get({Polianka.Topic.Warmer, :state}, nil)
    lag = Lag.report()
    nodes = ReleaseStatus.report()

    %{
      ok: banner == nil and not watch.wedged,
      store_banner: banner && inspect(banner),
      store: store_report(watch),
      warming: warm,
      backup: Polianka.BackupStatus.report(),
      growth: Polianka.Growth.report(),
      spawns_allowed: Polianka.EventStore.spawns_allowed?(),
      app: "polianka-elixir",
      version: to_string(Application.spec(:polianka, :vsn)),
      roles: Polianka.Config.get(:roles),
      proto: Polianka.Protocol.Generated.proto_version(),
      schema_hash: Polianka.Protocol.Generated.schema_hash(),
      uptime_s: div(up_ms, 1000),
      sessions: count(Polianka.Sessions),
      topics: count(Polianka.Topics),
      otp: to_string(:erlang.system_info(:otp_release)),
      downtime: Alive.downtime(),
      counters: Polianka.Counters.report(),
      latency: Polianka.Latency.report(),
      builds: Polianka.Jcode.Builds.health(),
      worktree_prune: Polianka.Worktrees.Prune.status(),
      commands_stuck: Stuck.report(),
      queues: Sampler.report(),
      topic_link: Polianka.TopicLink.Health.report(),
      topic_lag: lag,
      topic_nodes: nodes,
      warnings: warnings(lag, nodes)
    }
  end

  defp store_report(watch) do
    %{
      wedged: watch.wedged,
      misses: watch.misses,
      latency_ms: watch.latency_ms,
      last_ok_at: watch.last_ok_at,
      writer: watch.writer
    }
  end

  defp warnings(lag, nodes) do
    Lag.warnings(lag) ++
      ReleaseStatus.warnings(nodes) ++
      Alive.warnings() ++
      Polianka.Health.Signals.all_warnings() ++
      Polianka.Counters.warnings() ++
      Polianka.Jcode.Builds.warnings() ++
      Polianka.Growth.warnings(Polianka.Growth.report()) ++
      Polianka.Drill.warnings(Polianka.BackupStatus.report()) ++
      Stuck.warnings() ++ Sampler.warnings() ++ Polianka.TopicLink.Health.warnings()
  end

  defp count(sup) do
    if Process.whereis(sup), do: DynamicSupervisor.count_children(sup).active, else: 0
  catch
    # a supervisor going down between whereis and the call (node stop): health still answers
    :exit, _ -> 0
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

    [
      fights > 3 &&
        "Two processes are fighting over this topic (connection superseded more than 3 times in 10 min). Check for pi --resume in two terminals.",
      (is_integer(sk) and abs(sk) > 120) &&
        "Clock skew: this topic's workstation clock is #{round(abs(sk) / 60)} min #{if sk > 0, do: "behind", else: "ahead"}; ordering uses the hub's receive time.",
      triage > 120 && "The root re-ranked the inbox #{triage} times in the last hour (inbox.triage flood)."
    ]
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

  defp get(tab, k, d),
    do:
      (case :ets.lookup(tab, k) do
         [{_, v}] -> v
         _ -> d
       end)

  defp now, do: System.os_time(:second)

  defp table do
    case :ets.whereis(@tab) do
      :undefined ->
        me = self()

        pid =
          spawn(fn ->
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

      _ ->
        @tab
    end
  end
end

defmodule Polianka.Health.Alive do
  @moduledoc """
  Downtime banner (TS hub last-alive): `<data_dir>/last_alive` holds the unix time, rewritten
  every 30 s. At boot the previous value gives the downtime, kept for `downtime/0` (health)
  and shown as a warning for the first hour after boot when the gap exceeded 2 min.
  """
  use GenServer

  alias Polianka.Persist.Raw

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:path, :every]
    defstruct [:path, :every]
  end

  @every 30_000
  @key {__MODULE__, :downtime}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def path(dir \\ nil), do: Path.join(dir || Polianka.Config.get(:data_dir), "last_alive")

  @doc "`%{since, until, seconds}` of the gap before this boot, or nil."
  def downtime, do: :persistent_term.get(@key, nil)

  def warnings(now \\ System.os_time(:second)) do
    case downtime() do
      %{"seconds" => s, "until" => u} when s > 120 and now - u < 3600 ->
        [
          %{
            topic: nil,
            warning:
              "Polianka was down for #{fmt(s)} before this start (last alive #{DateTime.from_unix!(u - s) |> DateTime.to_iso8601()})."
          }
        ]

      _ ->
        []
    end
  end

  defp fmt(s) when s < 3600, do: "#{div(s, 60)} min"
  defp fmt(s), do: "#{div(s, 3600)} h #{div(rem(s, 3600), 60)} min"

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    p = path(opts[:dir])
    now = System.os_time(:second)

    d =
      with {:ok, b} <- File.read(p), {t, _} <- Integer.parse(String.trim(b)), t <= now do
        %{"since" => t, "until" => now, "seconds" => now - t}
      else
        _ -> nil
      end

    :persistent_term.put(@key, d)
    st = %State{path: p, every: opts[:every] || @every}
    beat(st)
    {:ok, st}
  end

  @impl true
  def handle_info(:beat, st),
    do:
      (
        beat(st)
        {:noreply, st}
      )

  @impl true
  def terminate(_, st), do: write(st.path)

  defp beat(st),
    do:
      (
        write(st.path)
        Process.send_after(self(), :beat, st.every)
      )

  defp write(p) do
    File.mkdir_p(Path.dirname(p))
    tmp = p <> ".tmp"

    with :ok <- Raw.write(:marker, tmp, Integer.to_string(System.os_time(:second))),
         do: Raw.rename(:marker, tmp, p)
  end
end
