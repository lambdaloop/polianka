defmodule Polianka.Topic.Supervisor do
  @moduledoc "Per-topic supervisor (§3.2): runs `Topic.Server`; temporary under `Polianka.Topics`."
  use Supervisor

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
    # The server's init consults Polianka.Topic.note_start/1 and refuses ({:stop, :errored}) once the
    # budget is used; max_restarts here is a backstop so a crash loop stays inside this subtree.
    Supervisor.init([{Polianka.Topic.Server, opts}], strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end
end
