defmodule Polianka.Topic.Cell do
  @moduledoc """
  One supervised unit per topic on core (step 20). `rest_for_one`, `:temporary` under `Polianka.Topics`:

      Topic.Cell <topic>
      ├ Topic.Server      projection, tables, tool calls
      └ Topic.Cell.Idle   heap compaction after 60 s idle, idle stop (flag :topic_idle_stop)

  Per-topic children added by later steps (Commands.Dispatch, Topic.Tools) go after the server so a
  server restart restarts them. A crash loop stays inside the cell: `Topic.note_start/1` refuses a start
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
  def children(opts), do: [{Polianka.Topic.Server, opts}, {Polianka.Topic.Cell.Idle, topic: Keyword.fetch!(opts, :topic)}]
end
