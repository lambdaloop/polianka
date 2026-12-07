defmodule Polianka.Topic.Owner do
  @moduledoc """
  Does this node own `topic` right now? Every path that starts a session or writes to a topic asks
  `local?/1` first (architecture S2, enforced by test/topic/owner_lint_test.exs).

  Until the topic-node move (B5, B6) every topic is local, so `local?/1` is true unless the topic was marked:

    * `:moved`  the topic's data lives on another node: nothing may start or write here
    * `:frozen` a migration window holds the topic: nothing may start or write, stop and close stay allowed

  `start_allowed?/1` adds the strict-start rule (flag `strict_no_autostart`, architecture B1): with the flag on a
  session may start (a dead daemon relaunched) only while the topic's TUI holds the root lease. The session layer
  sits below the edge and cannot read the lease itself, so the edge registers a gate function per topic
  (`put_gate/2`, a closure over the lease reader) and the session layer asks `start_allowed?/1`. A topic with no
  gate registered is allowed (nothing has attached it yet, the legacy path decides).

  Marks and gates live in `:persistent_term`: reads are on the hot path, writes are rare (a window, an attach of a
  topic seen for the first time since boot).
  """
  require Logger

  alias Polianka.Flags

  @marks {__MODULE__, :marks}
  @window {__MODULE__, :window}

  @doc "True unless the topic is marked moved or frozen on this node, or a migration window holds every topic."
  @spec local?(String.t() | nil) :: boolean
  def local?(topic), do: window() == nil and not Map.has_key?(marks(), topic)

  @doc "The migration window record `%{epoch, since_ms, sealed}`, or nil. While it exists no topic is local and every topic is frozen."
  @spec window() :: %{epoch: integer, since_ms: integer, sealed: boolean} | nil
  def window, do: :persistent_term.get(@window, nil)

  @doc "Start a window: every topic stops being local (starts refused, stop and close allowed). Events still land until `seal_all/0`."
  @spec freeze_all(integer, integer) :: :ok
  def freeze_all(epoch, since_ms), do: :persistent_term.put(@window, %{epoch: epoch, since_ms: since_ms, sealed: false})

  @doc "Refuse event writes too (after the drain): late writes are fenced out until `thaw_all/0` or the flip."
  @spec seal_all() :: :ok
  def seal_all do
    case window() do
      nil -> :ok
      w -> :persistent_term.put(@window, %{w | sealed: true})
    end
  end

  @doc "End the window. Per-topic marks stay."
  @spec thaw_all() :: :ok
  def thaw_all do
    :persistent_term.erase(@window)
    :ok
  end

  @doc "May events be appended to `topic` on this node? No for a moved or marked topic and for every topic of a sealed window."
  @spec writable?(String.t() | nil) :: boolean
  def writable?(topic), do: not Map.has_key?(marks(), topic) and not match?(%{sealed: true}, window())

  @doc "Mark `topic` as `:moved` or `:frozen`: it is no longer local."
  @spec mark(String.t(), :moved | :frozen) :: :ok
  def mark(topic, why) when is_binary(topic) and why in [:moved, :frozen] do
    :persistent_term.put(@marks, Map.put(marks(), topic, why))
  end

  @doc "Make `topic` local again (a window ended, a rollback moved it back)."
  @spec unmark(String.t()) :: :ok
  def unmark(topic) when is_binary(topic) do
    case marks() do
      m when map_size(m) == 0 -> :ok
      m -> :persistent_term.put(@marks, Map.delete(m, topic))
    end
  end

  @doc "True while a migration window holds the topic. Ask timers pause: the owner's clock does not run for a frozen topic (W7)."
  @spec frozen?(String.t() | nil) :: boolean
  def frozen?(topic), do: window() != nil or Map.get(marks(), topic) == :frozen

  @doc "The marks, `%{topic => :moved | :frozen}`."
  @spec marks() :: %{String.t() => :moved | :frozen}
  def marks, do: :persistent_term.get(@marks, %{})

  @doc "The reason text for a refused write or start."
  def not_local_text do
    case window() do
      %{since_ms: ms} ->
        "migration window in progress since #{Calendar.strftime(DateTime.from_unix!(ms, :millisecond), "%H:%M")} (UTC)"

      nil ->
        "topic is not on this node"
    end
  end

  @doc "Register the lease gate of `topic`: `fun.()` is true while a TUI holds the topic. Kept once per topic and kept when called again."
  @spec put_gate(String.t() | nil, (-> boolean)) :: :ok
  def put_gate(nil, _fun), do: :ok

  def put_gate(topic, fun) when is_function(fun, 0) do
    key = {__MODULE__, :gate, topic}
    if :persistent_term.get(key, nil) == nil, do: :persistent_term.put(key, fun)
    :ok
  end

  @doc "May a session of `topic` start (launch a daemon) now? See the module doc."
  @spec start_allowed?(String.t() | nil) :: boolean
  def start_allowed?(nil), do: true

  def start_allowed?(topic) do
    local?(topic) and home_allows?(topic) and (not Flags.on?(topic, :strict_no_autostart) or gate_allows?(topic))
  end

  # records lane H: once `topic_home` is switched `new` for the topic, only its stored home may start it (the marks
  # above live in memory and are lost on a restart; the record is not)
  defp home_allows?(topic), do: Polianka.TopicLink.HomeRec.may_start?(topic)

  defp gate_allows?(topic) do
    case :persistent_term.get({__MODULE__, :gate, topic}, nil) do
      nil -> true
      fun -> safe(fun)
    end
  end

  # a broken gate must not start a daemon
  defp safe(fun) do
    fun.() == true
  rescue
    e ->
      Logger.warning("owner gate raised, treating the start as not allowed: #{Exception.message(e)}")
      false
  end

  @doc "Forget gate and marks of `topic` (tests)."
  def forget(topic) do
    :persistent_term.erase({__MODULE__, :gate, topic})
    unmark(topic)
  end
end
