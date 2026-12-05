defmodule Polianka.Topic do
  @moduledoc """
  Public API of a topic (spec §3.2, §6.1, docs/phase1.md L1c). One `Topic.Cell` per topic under
  `Polianka.Topics` (DynamicSupervisor) runs the topic's single writer, `Topic.Server`.

  Every call has an explicit timeout and returns `{:error, :timeout}` (never exits the caller) or
  `{:error, :no_topic}` when the server is not running.

  Collaborators are configurable (the store and projection lanes land separately):

      config :polianka, Polianka.Topic,
        store: Polianka.EventStore,        # module: append/4, read/3, checkpoint_get/1, checkpoint_put/3, entity_put/4
        store_name: Polianka.EventStore,   # first argument of append/4
        projection: Polianka.Projection,   # module: new/0, apply/2, rows/2
        blobs: Polianka.Blobs              # module: put/2, exists?/2 (opts: store:)
  """
  alias Polianka.Topic.{Server, Tables}

  def config, do: Polianka.Config.module_opts(__MODULE__)
  def store, do: Keyword.get(config(), :store, Polianka.EventStore)
  def store_name, do: Keyword.get(config(), :store_name, Polianka.EventStore)
  def projection, do: Keyword.get(config(), :projection, Polianka.Projection)
  def blobs, do: Keyword.get(config(), :blobs, Polianka.Blobs)

  def via(topic), do: {:via, Registry, {Polianka.Registry, {:topic, topic}}}

  def whereis(topic) do
    case Registry.lookup(Polianka.Registry, {:topic, topic}) do
      # a stopped server stays registered until the registry sees its exit: never hand out a dead pid
      [{pid, _}] -> if Process.alive?(pid), do: pid, else: nil
      [] -> nil
    end
  end

  @doc "Create a native topic hosted on an Elixir edge (`host:` required). See `Polianka.Topic.Create`."
  defdelegate create(name, opts), to: Polianka.Topic.Create

  @doc """
  Start the topic's supervisor if needed. {:ok, server_pid} | {:error, :errored | term}.

  A start on demand (any caller but the background `Polianka.Topic.Warmer`, which passes
  `warm: true`) is counted in `demand/0` while it runs, so the warmer holds back and the
  demanded topic's replay gets the store writer first.
  """
  def ensure_started(topic, opts \\ []) when is_binary(topic) do
    case whereis(topic) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        {warm, opts} = Keyword.pop(opts, :warm, false)

        if warm do
          start(topic, opts)
        else
          c = demand_counter()
          :counters.add(c, 1, 1)

          try do
            start(topic, opts)
          after
            :counters.sub(c, 1, 1)
          end
        end
    end
  end

  @doc "Topic starts on demand in flight right now (see `ensure_started/2`)."
  def demand, do: :counters.get(demand_counter(), 1)

  defp demand_counter do
    case :persistent_term.get({__MODULE__, :demand}, nil) do
      nil ->
        # two first callers may each make one; each pairs its add/sub on the counter it got
        c = :counters.new(1, [:write_concurrency])
        :persistent_term.put({__MODULE__, :demand}, c)
        c

      c ->
        c
    end
  end

  defp start(topic, opts) do
    case whereis(topic) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        if errored?(topic) and not Keyword.get(opts, :force, false) do
          {:error, :errored}
        else
          spec = {Polianka.Topic.Cell, Keyword.put(opts, :topic, topic)}

          start_cell(topic, spec, 50)
        end
    end
  end

  defp start_cell(topic, spec, tries) do
    case DynamicSupervisor.start_child(Polianka.Topics, spec) do
      {:ok, _sup} ->
        wait_registered(topic, 50)

      {:error, {:already_started, _}} ->
        wait_registered(topic, 50)

      # an old cell of this topic is still ending (its queue named the conflict): try again once it is gone
      {:error, {:shutdown, {:failed_to_start_child, _, {:already_started, _}}}} when tries > 0 ->
        Process.sleep(10)
        if pid = whereis(topic), do: {:ok, pid}, else: start_cell(topic, spec, tries - 1)

      {:error, {:shutdown, {:failed_to_start_child, _, {:already_started, _}}}} ->
        wait_registered(topic, 0)

      {:error, e} ->
        {:error, e}
    end
  end

  defp wait_registered(topic, 0), do: if(p = whereis(topic), do: {:ok, p}, else: {:error, :not_started})

  defp wait_registered(topic, n) do
    case whereis(topic) do
      nil ->
        Process.sleep(10)
        wait_registered(topic, n - 1)

      pid ->
        {:ok, pid}
    end
  end

  @errored_cooldown_ms 300_000

  @doc """
  Restart budget (§3.2): every `Topic.Server` start is recorded; the 6th start within 60 s marks the
  topic errored (with the last crash reason) and the supervisor stops it instead of restarting, so a
  crash loop never escalates to `Polianka.Topics`. Kept in :persistent_term (written only on starts).
  """
  def errored(topic), do: errored(topic, System.monotonic_time(:millisecond))

  # a crash loop is parked for a cool-down, then the next ensure tries again (the restart budget starts empty)
  @doc false
  def errored(topic, now_ms) do
    case :persistent_term.get({__MODULE__, :errored, topic}, nil) do
      %{at_ms: at} = e ->
        if now_ms - at > @errored_cooldown_ms do
          clear_errored(topic)
          nil
        else
          e
        end

      other ->
        other
    end
  end

  def errored?(topic), do: errored(topic) != nil

  def clear_errored(topic) do
    :persistent_term.erase({__MODULE__, :errored, topic})
    :persistent_term.erase({__MODULE__, :starts, topic})
    :ok
  end

  @doc false
  def note_start(topic, now_ms \\ System.monotonic_time(:millisecond)) do
    starts = [now_ms | :persistent_term.get({__MODULE__, :starts, topic}, [])] |> Enum.filter(&(now_ms - &1 < 60_000))
    :persistent_term.put({__MODULE__, :starts, topic}, Enum.take(starts, 6))

    if length(starts) > 5 do
      :persistent_term.put({__MODULE__, :errored, topic}, %{
        reason: :restart_budget,
        at: DateTime.utc_now() |> DateTime.to_iso8601(),
        at_ms: System.monotonic_time(:millisecond)
      })

      :errored
    else
      :ok
    end
  end

  # ---- calls (all bounded) ----

  @doc "Append hub-origin events (maps with type/payload/node/takeaway/class). {:ok, [seq]}."
  def append(topic, events, timeout \\ Polianka.Config.get(:topic_call_ms)), do: call(topic, {:append, events}, timeout)

  @doc """
  Append copied history (a merge's page of another topic's events): committed like `append/3`, folded like a restore
  replay (one rollup pass per batch) and without the live effects of an append (no delegated-card wake, no dev/
  commit, no start-card launch). {:ok, [seq]}.
  """
  def import(topic, events, timeout \\ Polianka.Config.get(:topic_call_ms)), do: call(topic, {:import, events}, timeout)

  @doc "Projection of the topic: a handle on its read tables (no call into the server). `{:error, :no_topic}` when not running."
  def projection_state(topic, timeout \\ Polianka.Config.get(:topic_call_ms)), do: cached(topic, :projection, timeout)
  def rows(topic, table, timeout \\ Polianka.Config.get(:topic_call_ms)), do: cached(topic, {:rows, table}, timeout)
  @doc "Rows without the big columns pages do not show (effective_access, access, sandbox, prompt)."
  def slim_rows(topic, table, timeout \\ Polianka.Config.get(:topic_call_ms)),
    do: cached(topic, {:rows, table, :slim}, timeout)

  @doc "One row by primary key ({:ok, nil} when absent)."
  def row(topic, table, key, timeout \\ Polianka.Config.get(:topic_call_ms)),
    do: cached(topic, {:row, table, key}, timeout)

  def info(topic, timeout \\ Polianka.Config.get(:topic_call_ms)), do: call(topic, :info, timeout)

  @doc "Forget the projection and replay the stream (see `Polianka.Topic.Restore.rebuild/1`). Long on a big topic."
  def rebuild(topic, timeout \\ 600_000), do: call(topic, :rebuild, timeout)

  @doc "Fold the events a foreign writer committed to the store that this server missed over pubsub (the catch-up tick, now). `:ok` once it ran."
  def catch_up(topic, timeout \\ Polianka.Config.get(:topic_call_ms)), do: call(topic, :catch_up, timeout)

  @doc """
  Create a command for the topic's root (hub.py `create_command`): sent now when the root is connected,
  queued when the op is queueable (wire `x-op-meta` q), else `{:error, :offline_node}`.
  `attrs`: %{"op", "args", "node", "actor", "via", "idem_key"}.
  """
  def command(topic, attrs, timeout \\ Polianka.Config.get(:topic_call_ms)), do: call(topic, {:command, attrs}, timeout)

  @doc "Wait for a command's result. {:ok, cmd} (done or still pending at timeout)."
  def await_command(topic, id, timeout \\ Polianka.Config.get(:topic_call_ms)) do
    call(topic, {:await_command, id, timeout}, timeout + 1_000)
  end

  @doc "Send a failed, dead or expired command again under the same id: `{:ok, cmd}` (see `Polianka.Topic.CommandLog.retry/2`)."
  def retry_command(topic, id, timeout \\ Polianka.Config.get(:topic_call_ms)),
    do: call(topic, {:retry_command, id}, timeout)

  def get_command(topic, id, timeout \\ Polianka.Config.get(:topic_call_ms)),
    do: call(topic, {:get_command, id}, timeout)

  # Reads come straight from the topic's tables (`Polianka.Topic.Tables`, no call into the server). A miss means the
  # table is not ready: the server is still restoring (the call waits in its mailbox until init is done, then the
  # table is read again) or it is not running (`{:error, :no_topic}`).
  defp cached(topic, msg, timeout) do
    case lookup(topic, msg) do
      :miss ->
        with {:ok, _} <- call(topic, :info, timeout) do
          case lookup(topic, msg) do
            :miss -> {:error, :no_topic}
            hit -> hit
          end
        end

      hit ->
        hit
    end
  end

  defp lookup(topic, {:rows, t}), do: Tables.rows(topic, t)
  defp lookup(topic, {:rows, t, :slim}), do: Tables.slim_rows(topic, t)
  defp lookup(topic, {:row, t, k}), do: Tables.row(topic, t, k)

  defp lookup(topic, :projection), do: projection_handle(topic)

  # a Store-backed projection is only the table handle: rows, row and dump read the table and never aux. Only a
  # table that is `ready?` has one (`Tables.handle/1`): while a restore is loading it, this is a :miss.
  @doc false
  def projection_handle(topic) do
    case Tables.handle(topic) do
      nil -> :miss
      tid -> {:ok, Polianka.Projection.new_store(tid)}
    end
  end

  # a topic call that ran out of time is an error to the caller, and a logged, counted one for us
  defp timed_out(topic, msg, timeout) do
    what = if is_tuple(msg), do: elem(msg, 0), else: msg
    Polianka.Counters.fallback(:topic_call_timeout, {topic, what, timeout})
    require Logger
    Logger.warning("topic #{inspect(topic)} call #{inspect(what)} timed out after #{timeout} ms")
    {:error, :timeout}
  end

  @doc false
  def call(topic, msg, timeout) do
    case whereis(topic) do
      nil ->
        {:error, :no_topic}

      pid ->
        try do
          GenServer.call(pid, msg, timeout)
        catch
          :exit, {:timeout, _} -> timed_out(topic, msg, timeout)
          :exit, {:noproc, _} -> {:error, :no_topic}
          :exit, {reason, _} -> {:error, {:exit, reason}}
        end
    end
  end

  defdelegate server_child_spec(opts), to: Server, as: :child_spec
end
