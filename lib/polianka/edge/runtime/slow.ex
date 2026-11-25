defmodule Polianka.Edge.Runtime.Slow do
  @moduledoc """
  Runs one slow piece of IO for the edge runtime off its process.

  `run_io/5` starts `fun` as a `Polianka.Tasks` child and returns at once. The runtime keeps the job in
  `st.io[key]` (who waits, when it started, its deadline). The result comes back as `{:io_done, key, result}`;
  a task that dies is reported as `{:io_done, key, {:error, {:down, reason}}}`, and a job past its deadline as
  `{:io_done, key, {:error, :timeout}}` (logged once, the late result is dropped). One job per key at a time:
  a second `run_io` with a key in flight answers `:busy`.

  With `async: false` (flag `:runtime_async_io` off) `fun` runs inline and its result is returned as `{:inline, result}`.
  """
  require Logger

  @type key :: term

  @doc "Start `fun` for `key`. `{:started, st}`, `{:busy, st}` or, with `async: false`, `{:inline, result}`."
  def run_io(st, key, fun, deadline_ms, opts \\ []) when is_function(fun, 0) do
    cond do
      Map.has_key?(st.io, key) ->
        {:busy, st}

      Keyword.get(opts, :async, true) == false ->
        {:inline, safe(fun)}

      true ->
        server = st.server
        {:ok, pid} = Task.Supervisor.start_child(Polianka.Tasks, fn -> send(server, {:io_done, key, safe(fun)}) end)
        entry = %{
          from: opts[:from], ctx: opts[:ctx], started: System.monotonic_time(:millisecond),
          deadline: deadline_ms, pid: pid, ref: Process.monitor(pid), waiters: [],
          timer: Process.send_after(server, {:io_deadline, key}, deadline_ms)
        }
        {:started, %{st | io: Map.put(st.io, key, entry)}}
    end
  end

  @doc "Is a job in flight for `key`?"
  def running?(st, key), do: Map.has_key?(st.io, key)

  @doc "Park `from` until the job for `key` finishes (the runtime replies to every waiter then)."
  def wait(st, key, from) do
    %{st | io: Map.update!(st.io, key, &%{&1 | waiters: [from | &1.waiters]})}
  end

  @doc "Remove the job for `key` (cancelling its timer and monitor). `{entry | nil, st}`."
  def take(st, key) do
    case Map.pop(st.io, key) do
      {nil, _} ->
        {nil, st}

      {e, io} ->
        Process.cancel_timer(e.timer)
        Process.demonitor(e.ref, [:flush])
        {e, %{st | io: io}}
    end
  end

  @doc "The deadline of `key` passed: kill its task and return `{entry | nil, st}` (the runtime then finishes it with `{:error, :timeout}`)."
  def expire(st, key) do
    case take(st, key) do
      {nil, st} ->
        {nil, st}

      {e, st} ->
        Process.exit(e.pid, :kill)
        Logger.warning("edge runtime: io #{inspect(key)} past its #{e.deadline} ms deadline")
        {e, st}
    end
  end

  @doc "A task went down before reporting: `{key, entry, st}` for the job it ran, or `nil`."
  def down(st, ref) do
    with {key, _} <- Enum.find(st.io, fn {_, e} -> e.ref == ref end) do
      {e, st} = take(st, key)
      {key, e, st}
    end
  end

  defp safe(fun) do
    fun.()
  catch
    k, e -> {:error, {k, e}}
  end
end
