defmodule Polianka.Edge.Runtime.Defer do
  @moduledoc """
  A command or call whose answer needs slow IO (file, git, daemon, a session's reply) is answered later, from a task.

  `start/4` runs `job` off the topic edge (`Slow.run_io`, key `{:defer, n}`) and returns `{{:defer, key}, st}`. The
  caller (`TopicEdge.Calls` for a call, `Casts` for a cast) turns that into `{:noreply, st}` and `attach/3`es the
  caller's `from` to the job. When the job reports, `finished/4` runs the continuation `{mod, fun, args}` on the topic
  edge as `apply(mod, fun, [st, result | args])`, which answers `{reply, st}`, and replies to `from` with `reply`.

  Jobs return a value that is not `{:error, _}`: a raising job, a killed task and a deadline come back as `{:error, why}`
  and the continuation decides what to answer. `run/5` is `start/4` for a command sent through the topic edge (it carries
  `"_defer" => true`) and runs the job inline for a command applied from inside the runtime, which has no `from`.
  """
  alias Polianka.Edge.Runtime.Slow
  import Polianka.Edge.Runtime.Util, only: [err: 1]
  require Logger

  @ms 30_000

  @doc "Start `job` off the topic edge; the continuation `{m, f, a}` answers later. `{{:defer, key}, st}`."
  def start(st, job, {_m, _f, _a} = cont, ms \\ @ms) do
    key = {:defer, System.unique_integer([:positive])}

    case Slow.run_io(st, key, job, ms, ctx: cont) do
      {:started, st} -> {{:defer, key}, st}
      {:busy, st} -> {err("busy"), st}
    end
  end

  @doc "`start/4` for a command that came through the topic edge, inline for one applied inside the runtime."
  def run(%{"_defer" => true}, st, job, cont, ms), do: start(st, job, cont, ms)
  def run(_c, st, job, {m, f, a}, _ms), do: apply(m, f, [st, safe(job) | a])

  @doc "The reply of a call or command: `{:reply, r, st}`, or `{:noreply, st}` when it is deferred to `from`."
  def settle({:defer, key}, st, from), do: {:noreply, attach(st, key, from)}
  def settle(reply, st, _from), do: {:reply, reply, st}

  @doc "A deferred cast or internal command has nobody to answer: the state."
  def drop({_reply, st}), do: st

  @doc "Whom to answer when the job `key` finishes."
  def attach(st, key, from) do
    case st.io do
      %{^key => e} -> %{st | io: Map.put(st.io, key, %{e | from: from})}
      _ -> st
    end
  end

  @doc "The job `key` reported `res` (or failed, or timed out): continue, answer `from`."
  def finished(st, key, nil, _res) do
    Logger.warning("edge runtime: late result for #{inspect(key)} dropped")
    st
  end

  def finished(st, key, e, res) do
    {m, f, a} = e.ctx

    {reply, st} =
      try do
        apply(m, f, [st, res | a])
      rescue
        ex ->
          Logger.warning("edge runtime: continuation of #{inspect(key)} failed: #{Exception.message(ex)}")
          {err(Exception.message(ex)), st}
      end

    if e.from, do: GenServer.reply(e.from, reply)
    st
  end

  @doc "A command reply for a job that failed: `{:error, why}`."
  def failure({:error, {:down, cause}}), do: err("task went down: #{inspect(cause, limit: 5)}")
  def failure({:error, :timeout}), do: err("timed out")
  def failure({:error, cause}), do: err(inspect(cause, limit: 5))

  defp safe(job) do
    job.()
  catch
    k, e -> {:error, {k, e}}
  end
end
