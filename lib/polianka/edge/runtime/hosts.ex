defmodule Polianka.Edge.Runtime.Hosts do
  @moduledoc """
  Per-topic supervisor for the host libraries next to the topic's `Root.Server`:
  `Polianka.Actions.Server`, a `Polianka.Watches` hub and a feed supervisor that forwards
  session `background_progress` events into `Polianka.Jobs`. One_for_one with its own
  restart budget so a crash here never reaches Root.Server or sessions; when the budget
  is spent the runtime (which traps exits) just marks the topic's hosts down.
  """
  use Supervisor
  alias Polianka.Edge.Runtime.HostDeps

  def actions_name(topic), do: {:via, Registry, {Polianka.Registry, {:actions, topic}}}
  def watches_name(topic), do: Module.concat(Polianka.Watches.Hubs, Base.url_encode64(topic, padding: false))
  def feeds_name(topic), do: {:via, Registry, {Polianka.Registry, {:host_feeds, topic}}}

  def actions(topic), do: lookup({:actions, topic})
  def feeds(topic), do: lookup({:host_feeds, topic})

  def watches(topic) do
    n = watches_name(topic)
    if Process.whereis(n), do: n
  end

  @doc "Pause (archive) or resume (unarchive) the topic's watch hub, off the runtime process."
  def pause_watches(st, topic, on?, why) do
    Polianka.Edge.Runtime.run(st, fn ->
      if hub = watches(topic), do: Polianka.Watches.topic_pause(hub, on?, why)
    end)
  end

  defp lookup(key) do
    case Registry.lookup(Polianka.Registry, key) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    topic = Keyword.fetch!(opts, :topic)
    root = Keyword.fetch!(opts, :root)
    dir = Path.join([root, "hosts", Base.url_encode64(topic, padding: false)])
    File.mkdir_p!(dir)

    children = [
      {DynamicSupervisor, name: feeds_name(topic), strategy: :one_for_one, max_restarts: 20},
      %{
        id: :actions,
        start:
          {Polianka.Actions.Server, :start_link,
           [
             [
               repo: opts[:repo] || root,
               rt_dir: Path.join(dir, "actions"),
               dev_dir: opts[:dev_dir] || opts[:repo] || root,
               root_sid: opts[:root_sid],
               topic: topic,
               name: actions_name(topic),
               deps: Map.merge(HostDeps.actions(), opts[:actions_deps] || %{})
             ]
           ]}
      },
      %{
        id: :watches,
        type: :supervisor,
        start:
          {Polianka.Watches, :start_link,
           [
             [
               name: watches_name(topic),
               cfg: Map.merge(HostDeps.watches(opts[:watch_cfg], topic), %{topic: topic, dir: Path.join(dir, "watches")})
             ]
           ]}
      }
    ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end
end
