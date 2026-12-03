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
  alias Polianka.Flags
  alias Polianka.Topic.Owner
  require Logger

  @doc "Lease length in milliseconds (config root_lease_ms)."
  def ttl_ms, do: Polianka.Config.get(:root_lease_ms)

  @doc "Renew the lease for the state's topic. Returns `{was_attached?, st}`; was_attached? is false when the lease had lapsed or never existed."
  def attach(st) do
    if Owner.local?(st.topic) do
      was? = attached?(st)
      put(st, st.topic, now() + ttl_ms())
      register_gate(st)
      unless was?, do: Logger.info("topic #{st.topic}: root lease attached (its jcode renews it)")
      {was?, st}
    else
      # S2: a topic that moved (or is frozen for a window) takes no lease here
      Logger.info("topic #{st.topic}: attach refused, #{Owner.not_local_text()}")
      {false, st}
    end
  end

  # the session layer cannot read the lease (it sits below the edge): it asks the Owner gate this closure answers
  defp register_gate(st) do
    keep = Map.take(st, [:mirror, :inst, :topic])
    Owner.put_gate(st.topic, fn -> attached?(keep) end)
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

  # ---- close sticks (B1, strict_no_autostart) ----
  #
  # The TUI's heartbeat (`topic_attach <pid>`, every 5 s) is a lease renewal, so a heartbeat in flight when its
  # launcher exits re-attached a topic that had just been closed (F3: 3.6 s after the close). Under the flag the node
  # remembers the pids that renewed this lease. At close those pids move to a closed list for an hour: a heartbeat
  # from one of them is refused (no lease, no boot, no replay) until a new pjcode (a new pid) attaches.
  @closed_ttl_ms 3_600_000
  @pids_max 64

  @doc "Record the launcher pid of a renewing TUI (flag strict_no_autostart on, pid given)."
  def note_pid(st, pid) do
    with true <- strict?(st), p when is_binary(p) <- norm_pid(pid), tab when not is_nil(tab) <- tab(st) do
      pids = Mirror.mget(tab, {:root_pids, st.topic}) || []
      unless p in pids, do: Mirror.mput(tab, {:root_pids, st.topic}, Enum.take([p | pids], @pids_max))
    end

    st
  end

  @doc "Is `pid` a launcher whose topic was closed (flag on)? Its heartbeat must not renew the lease."
  def closed_pid?(st, pid) do
    with true <- strict?(st), p when is_binary(p) <- norm_pid(pid), tab when not is_nil(tab) <- tab(st) do
      cutoff = now() - @closed_ttl_ms
      Enum.any?(Mirror.mget(tab, {:closed_pids, st.topic}) || [], fn {q, at} -> q == p and at > cutoff end)
    else
      _ -> false
    end
  end

  @doc "Close the topic's lease: `clear/1`, and under the flag the renewing pids become closed pids."
  def close(st) do
    with true <- strict?(st), tab when not is_nil(tab) <- tab(st) do
      cutoff = now() - @closed_ttl_ms
      kept = Enum.filter(Mirror.mget(tab, {:closed_pids, st.topic}) || [], fn {_q, at} -> at > cutoff end)
      fresh = for p <- Mirror.mget(tab, {:root_pids, st.topic}) || [], do: {p, now()}
      Mirror.mput(tab, {:closed_pids, st.topic}, Enum.take(fresh ++ kept, @pids_max))
      Mirror.mput(tab, {:root_pids, st.topic}, [])
    end

    clear(st)
  end

  defp strict?(st), do: Flags.on?(st.topic, :strict_no_autostart)

  defp norm_pid(nil), do: nil
  defp norm_pid(p) when is_binary(p) and p != "", do: p
  defp norm_pid(p) when is_integer(p), do: Integer.to_string(p)
  defp norm_pid(_), do: nil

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
