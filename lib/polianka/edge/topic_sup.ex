defmodule Polianka.Edge.TopicSup do
  @moduledoc """
  One supervisor per topic under `Polianka.Edge.Topics` (step 10), `rest_for_one`: the topic's `Edge.TopicEdge` first,
  the topic's Root.Server and hosts follow it once they move here. Sessions are not children: they live under
  `Polianka.Sessions` and keep running when this tree restarts.
  """
  use Supervisor, restart: :temporary

  @vsn 1

  def start_link(topic), do: Supervisor.start_link(__MODULE__, topic, name: {:via, Registry, {Polianka.Registry, {:topic_sup, topic}}})

  @impl true
  def init(topic), do: Supervisor.init([{Polianka.Edge.TopicEdge, topic}], strategy: :rest_for_one, max_restarts: 5, max_seconds: 60)
end
