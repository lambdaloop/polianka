defmodule Polianka.Edge.Outbox do
  @moduledoc """
  Ordered, retried delivery of messages to one session.

  A message the hub accepted must reach the session even when its Session.Server is briefly absent
  (relaunch after a grant, hot reload, host restart: `:noproc`), slow (call timeout) or errored and
  about to be restarted. One worker per session runs deliveries in order; a failed attempt is retried
  with backoff until `deadline_ms`, and later messages wait behind it, so order holds. Sends carrying
  a hub command id are deduplicated by Session.Server (seen_cmds), so a retry after a timeout that did
  land is not sent twice.
  """
  require Logger

  @retry_errors [:noproc, :errored, :not_running, :closed, :timeout, :disconnected]

  @doc "Queue `fun` for `sid`; `fun` returns :ok | {:ok, _} | {:error, reason} or exits."
  def deliver(sid, fun, opts \\ []) when is_function(fun, 0) do
    key = {:outbox, sid}
    job = {fun, opts}
    send(worker(key, sid), {:job, job})
    :ok
  end

  # the worker registers before the caller sends, so two deliveries in a row keep their order
  defp worker(key, sid) do
    case Registry.lookup(Polianka.Registry, key) do
      [{pid, _}] -> pid
      [] ->
        me = self()
        ref = make_ref()
        {:ok, pid} = Task.Supervisor.start_child(Polianka.Tasks, fn ->
          case Registry.register(Polianka.Registry, key, nil) do
            {:ok, _} -> send(me, {ref, self()}); __MODULE__.loop(sid, [])
            {:error, {:already_registered, other}} -> send(me, {ref, other})
          end
        end)
        receive do
          {^ref, p} -> p
        after 5_000 -> pid
        end
    end
  end

  @doc false
  # fully qualified calls: a hot reload moves an idle worker onto the new code
  def loop(sid, []) do
    receive do
      {:job, j} -> __MODULE__.loop(sid, [j])
    end
  end
  def loop(sid, [job | rest]) do
    attempt(sid, job, 0, now() + deadline(job))
    loop(sid, rest ++ drain())
  end

  defp drain do
    receive do
      {:job, j} -> [j | drain()]
    after 0 -> []
    end
  end

  defp attempt(sid, {fun, opts} = job, n, until) do
    res = try do
      fun.()
    catch
      :exit, {r, _} -> {:error, exit_reason(r)}
      :exit, r -> {:error, exit_reason(r)}
      k, e -> {:crash, {k, e}}
    end
    case res do
      {:error, r} ->
        if retry?(r) and now() < until do
          if n == 0, do: Logger.info("outbox #{sid}: delivery waits (#{inspect(r)}), retrying")
          Process.sleep(backoff(n, opts))
          attempt(sid, job, n + 1, until)
        else
          Logger.warning("outbox #{sid}: delivery failed after #{n + 1} attempts: #{inspect(r, limit: 10)}")
          if f = opts[:on_fail], do: safe(fn -> f.(r) end)
        end
      {:crash, e} ->
        Logger.warning("outbox #{sid}: delivery crashed: #{inspect(e, limit: 10)}")
        if f = opts[:on_fail], do: safe(fn -> f.({:crash, e}) end)
      _ ->
        if n > 0, do: Logger.info("outbox #{sid}: delivered after #{n + 1} attempts")
    end
  end

  defp exit_reason(r) when r in [:noproc, :timeout, :normal, :shutdown, :killed], do: (if r in [:normal, :shutdown, :killed], do: :noproc, else: r)
  defp exit_reason({:shutdown, _}), do: :noproc
  defp exit_reason(r), do: r

  defp retry?(r) when r in @retry_errors, do: true
  defp retry?(_), do: false

  defp backoff(n, opts), do: min((opts[:base_ms] || 100) * Integer.pow(2, min(n, 6)), opts[:max_ms] || 2_000)
  defp deadline({_, opts}), do: opts[:deadline_ms] || Application.get_env(:polianka, :outbox_deadline_ms, 600_000)
  defp now, do: System.monotonic_time(:millisecond)
  defp safe(f), do: (try do f.() catch _, _ -> :ok end)
end
