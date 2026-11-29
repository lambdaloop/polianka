defmodule Polianka.Edge.Runtime.Lease do
  @moduledoc """
  The topic's root lease: a topic and its sessions start, or restart, only while a jcode TUI that Lili opened for
  the topic is attached. The TUI renews the lease with a `topic_attach` heartbeat (bin/polianka-leave, every 5 s).
  The lease lapses `root_lease_ms` (20 s) after its last renewal. A lapse never stops work that is already running
  (the TUI's exit does that, see Lifecycle): it only blocks new starts.

  The lease lives in the node's mirror ETS table under `{:root_lease, topic}`, not in the topic edge's memory, so
  node-level code (the stale-build restarts run in the node process) reads the same lease as the topic edges. The
  table is per node instance: after a hub restart every topic is unattached until its TUI renews.
  """
  alias Polianka.Edge.Runtime.Mirror
  require Logger

  @doc "Lease length in milliseconds (config root_lease_ms)."
  def ttl_ms, do: Polianka.Config.get(:root_lease_ms)

  @doc "Renew the lease for the state's topic. Returns `{was_attached?, st}`; was_attached? is false when the lease had lapsed or never existed."
  def attach(st) do
    was? = attached?(st)
    put(st, st.topic, now() + ttl_ms())
    unless was?, do: Logger.info("topic #{st.topic}: root lease attached (its jcode renews it)")
    {was?, st}
  end

  @doc "True while the state's topic has its lease renewed in time."
  def attached?(st), do: attached?(st, st.topic)

  @doc "True while `topic` has its lease renewed in time (node-level callers pass the session's topic)."
  def attached?(st, topic) do
    case get(st, topic) do
      nil -> false
      expiry -> expiry > now()
    end
  end

  @doc "The refusal given to a start while the topic's jcode is not attached."
  def not_running, do: "topic not running: open the topic from its jcode to start it"

  @doc "Drop the lease of the state's topic: its TUI closed."
  def clear(st) do
    Logger.info("topic #{st.topic}: root lease cleared (its jcode closed)")
    put(st, st.topic, nil)
    st
  end

  defp get(st, topic) do
    case tab(st) do
      nil -> nil
      tab -> Mirror.mget(tab, {:root_lease, topic})
    end
  end

  defp put(st, topic, value) do
    case tab(st) do
      nil -> :ok
      tab -> Mirror.mput(tab, {:root_lease, topic}, value)
    end
  end

  # the mirror table: a topic edge holds it as `mirror`; the node state has only its instance name
  defp tab(st) do
    case {Map.get(st, :mirror), Map.get(st, :inst)} do
      {tab, _} when not is_nil(tab) -> tab
      {nil, inst} when is_atom(inst) and not is_nil(inst) -> named(Mirror.mirror_table(inst))
      _ -> nil
    end
  end

  defp named(name) do
    if :ets.whereis(name) == :undefined, do: nil, else: name
  end

  defp now, do: System.monotonic_time(:millisecond)
end
