defmodule Polianka.TopicLink.HomeWorld do
  @moduledoc """
  What `Polianka.TopicLink.HomeRec` reads and does on one machine for a topic: count its running and starting
  sessions, stop them, and gate new starts. The default implementation uses the live runtime
  (`Polianka.Migrate.Live`) and the node-local marks of `Polianka.Topic.Owner`; tests pass a fake module as
  `state.world`.
  """

  alias Polianka.Migrate.Live
  alias Polianka.Topic.Owner

  @doc "`%{daemons, starting, child}` for `topic` on this machine."
  @callback facts(topic :: String.t()) :: %{daemons: non_neg_integer, starting: non_neg_integer, child: boolean}

  @doc "Stop every session of `topic` here (started once per move; the reconciler remembers it)."
  @callback stop(topic :: String.t()) :: :ok | {:error, term}

  @doc "Refuse new starts of `topic` here."
  @callback block(topic :: String.t()) :: :ok

  @doc "Allow starts of `topic` here again."
  @callback allow(topic :: String.t()) :: :ok

  @behaviour __MODULE__

  @impl true
  def facts(topic) do
    rows = Live.sessions(topic)
    running = Enum.count(rows, &(&1["status"] in ["live", "running"]))
    starting = Enum.count(rows, &(&1["status"] == "starting"))
    %{daemons: running, starting: starting, child: false}
  end

  @impl true
  def stop(topic), do: Live.close(topic)

  @impl true
  def block(topic) do
    if Owner.marks()[topic] != :moved, do: Owner.mark(topic, :moved)
    :ok
  end

  @impl true
  def allow(topic) do
    if Owner.marks()[topic] == :moved, do: Owner.unmark(topic)
    :ok
  end
end
