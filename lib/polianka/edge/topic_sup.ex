defmodule Polianka.Edge.TopicSup do
  @moduledoc """
  One supervisor per topic under the node's `Polianka.Edge.Node.Topics` (step 10), `rest_for_one`: the topic's
  `Edge.TopicEdge` first, then (started by the edge as it needs them, temporary) the topic's `Root.Server` and
  `Hosts`. A crashed edge restarts and recovers its topic from the session table; the root and hosts it had
  started are not restarted by the supervisor (the edge ensures them again), so no one holds a stale pid.
  Registered in `Polianka.Registry` as `{:topic_sup, inst, topic}`.
  """
  use Supervisor, restart: :temporary

  def start_link({inst, topic}),
    do: Supervisor.start_link(__MODULE__, {inst, topic}, name: {:via, Registry, {Polianka.Registry, key(inst, topic)}})

  defp key(inst, topic), do: {:topic_sup, inst, topic}

  @impl true
  def init({inst, topic}),
    do:
      Supervisor.init([{Polianka.Edge.TopicEdge, {inst, topic}}],
        strategy: :rest_for_one,
        max_restarts: 5,
        max_seconds: 60
      )
end
