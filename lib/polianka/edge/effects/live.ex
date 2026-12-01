defmodule Polianka.Edge.Effects.Live do
  @moduledoc "The real effects of the edge command families: sessions, the broker, the harness, tasks and the disk."
  @behaviour Polianka.Edge.Effects

  alias Polianka.Broker.Glue, as: BrokerGlue
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Answers, Defer, Launch, Rpc, Sessions, Stale}
  alias Polianka.Harness.H

  @impl true
  def publish(st, s, type, payload), do: Runtime.publish(st, s, type, payload)

  @impl true
  def send_message(st, sid, text), do: Runtime.mod(st).send_message(sid, text)

  @impl true
  def deliver_message(st, sid, text) do
    m = Runtime.mod(st)
    Answers.deliver(st, sid, fn -> m.send_message(sid, text) end)
  end

  @impl true
  def history(st, sid) do
    m = Runtime.mod(st)

    if function_exported?(m, :call, 3),
      do: m.call(sid, H.history(), 2_000),
      else: {:error, :unsupported}
  end

  @impl true
  def rpc_async(st, s, req), do: Runtime.run(st, fn -> Rpc.rpc(st, s, req) end)

  @impl true
  def deliver_rpc(st, mgr, req, cid, actor),
    do: Answers.deliver(st, mgr["id"], fn -> Rpc.rpc(st, mgr, req, cid, actor) end)

  @impl true
  def finalize_when_idle(st, sid) do
    me = self()
    m = Runtime.mod(st)
    every = st.o[:restart_poll_ms] || 500
    deadline = System.monotonic_time(:millisecond) + (st.o[:restart_wait_ms] || 6 * 3_600_000)

    Runtime.run(st, fn ->
      Sessions.wait_idle(m, sid, every, deadline)
      send(me, {:finalize_complete, sid})
    end)
  end

  @impl true
  def send_when_up(st, sid, text) do
    m = Runtime.mod(st)
    deadline = System.monotonic_time(:millisecond) + (st.o[:reopen_wait_ms] || 120_000)

    Runtime.run(st, fn ->
      Sessions.wait_up(m, sid, st.o[:restart_poll_ms] || 200, deadline) && m.send_message(sid, text)
    end)
  end

  @impl true
  def defer(c, st, job, cont, ms), do: Defer.run(c, st, job_fun(st, job), cont, ms)

  defp job_fun(st, {:busy_in, sid}) do
    m = Runtime.mod(st)
    fn -> {:done, Sessions.busy_in?(m, sid)} end
  end

  # a close now: the stops and reaps of each run, then how many processes are left in the runs of the closed sessions
  defp job_fun(st, {:close_now, groups, ids}) do
    fn ->
      Stale.close_now_io(st, groups)

      {:done,
       Enum.reduce(ids, 0, fn id, n ->
         n + length(H.procs(Launch.run_of(st, Polianka.Edge.Runtime.Mirror.row(st, id))))
       end)}
    end
  end

  defp job_fun(_st, {:write_files, root, files}), do: fn -> {:done, write_all(root, files)} end

  defp write_all(root, files) do
    Enum.reduce_while(files, :ok, fn f, :ok ->
      dest = Path.join(root, f["path"])

      with :ok <- File.mkdir_p(Path.dirname(dest)),
           :ok <- Polianka.Persist.Raw.write(:workfile, dest, f["text"]),
           do: {:cont, :ok},
           else: (e -> {:halt, e})
    end)
  end

  @impl true
  def broker_answer(st, ask, approver, option),
    do: BrokerGlue.answer(st.o[:broker] || Polianka.Broker, ask, approver, option)

  @impl true
  def create_grant(_st, attrs, path), do: BrokerGlue.create_grant(attrs, path)

  @impl true
  def revoke_grant(_st, gid, sid, topic, path), do: BrokerGlue.revoke_grant(gid, sid, topic, path)

  @impl true
  def put_view(_st, root, view) do
    Polianka.Root.Server.put_view(root, view)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def studio_undo(_st, cwd, sid, force?) do
    Polianka.Studio.Turns.undo(cwd, sid, force: force?)
  rescue
    e -> {:error, "git_failed", Exception.message(e)}
  end

  @impl true
  def release(st, sid, run), do: Runtime.release_fun(st.o).(sid, run)

  @impl true
  def procs(_st, run), do: H.procs(run)
end
