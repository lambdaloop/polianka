defmodule Polianka.Topic.Cell do
  @moduledoc """
  One supervised unit per topic on core (step 20). `rest_for_one`, `:temporary` under `Polianka.Topics`:

      Topic.Cell <topic>
      ├ Commands.Queue    command log consumer (spec "Commands.Dispatch", step 06)
      ├ Topic.Writer      direct event path: one batching appender per topic (step 21, flag :direct_events)
      ├ Topic.Server      projection, tables, tool calls (Topic.Tools is a pure module over the server's state)
      └ Topic.Cell.Idle   idle stop (flag :topic_idle_stop)

  The queue is first so a server crash does not restart it (in-flight sends survive and are retargeted). A crash loop stays inside the cell: `Topic.note_start/1` refuses a start
  once the budget is used and `max_restarts` here is the backstop.
  """
  use Supervisor
  @vsn 1

  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :topic)},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :temporary
    }
  end

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Supervisor.init(children(opts), strategy: :rest_for_one, max_restarts: 5, max_seconds: 60)
  end

  @doc false
  def children(opts) do
    topic = Keyword.fetch!(opts, :topic)

    # the queue comes first: a server restart must not restart it (its in-flight sends keep going and are
    # retargeted to the new server); a queue restart restarts the server, which hands over its open commands
    [
      Polianka.Commands.Queue.cell_spec(topic),
      {Polianka.Topic.Writer, topic: topic},
      {Polianka.Topic.Server, opts},
      {Polianka.Topic.Cell.Idle, topic: topic}
    ]
  end
end
