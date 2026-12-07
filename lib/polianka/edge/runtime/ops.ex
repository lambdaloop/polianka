defmodule Polianka.Edge.Runtime.Ops do
  @moduledoc """
  The small helpers every edge module uses on a topic edge's state (step 10; `Edge.Runtime` delegates to them):
  write or update a session row, publish an event, run a task, the session module and start/stop/release funs,
  tmp cleanup, the children view of a topic and the delivery-failed callback.
  """
  require Logger
  alias Polianka.Edge.Runtime.{Cmd, Launch, Roots, TmpCleanup}
  alias Polianka.Edge.SessionTable
  alias Polianka.Harness.H
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util

  # ---- B29/B31/R11: a topic whose manager (its pi root) is gone or parked errored gets relaunched

  @doc false
  def root_children(st, topic) do
    for {_, c} <- rows(st), c["topic"] == topic, c["role"] not in ["manager", "root"] do
      sp = c["spawn"] || %{}

      reject_nil(%{
        "id" => c["id"],
        "name" => c["name"],
        "mode" => sp["mode"] || c["mode"],
        "role" => if(c["role"] in [nil, "worker"], do: nil, else: c["role"]),
        "parent" => c["parent"],
        "depth" => c["depth"],
        "model" => c["model"],
        "thinking" => c["thinking"],
        "status" => c["status"],
        "cwd" => c["cwd"],
        "scratch_dir" => scratch_dir(c["name"]),
        "access" => c["access"],
        "settings" => c["settings"]
      })
    end
    |> Enum.sort_by(& &1["id"])
  end

  defp scratch_dir(name) when is_binary(name), do: "dev/sessions/" <> name
  defp scratch_dir(_), do: nil

  # one Root.Server per topic that has a manager session on this edge, linked (restarted on EXIT)
  # TS defaultChildRole (ext/src/prompts/kinds.ts): a child without a role gets its mode's
  # default, which decides its tool list (build -> builder has hub_watch, worker does not)
  @doc false
  def child_role(c) do
    case Polianka.Settings.launch_family(c) do
      "build" -> "builder"
      "ops" -> "operator"
      "studio" -> "studio"
      _ -> "thread"
    end
  end

  # H9/H5: a message the hub accepted that the outbox gave up on is not left showing "delivered":
  # input.delivered with how "failed" turns its bubble into "not sent" with Resend
  @doc false
  def delivery_failed(st, s, c, cid) do
    fn cause ->
      Logger.warning("edge runtime: message #{inspect(cid)} to #{s["id"]} not delivered: #{inspect(cause, limit: 5)}")

      publish(
        st,
        s,
        "input.delivered",
        reject_nil(%{
          "node" => s["id"],
          "cmd" => cid,
          "via" => c["via"],
          "how" => "failed",
          "reason" => inspect(cause, limit: 5)
        })
      )
    end
  end

  @doc false
  def run(_st, f) do
    # the start is a synchronous call into the one Polianka.Tasks supervisor: time it on its own
    Cmd.timed("run start_child", "edge", fn ->
      {:ok, _} =
        Task.Supervisor.start_child(Polianka.Tasks, fn ->
          try do
            f.()
          catch
            k, e -> Logger.warning("edge runtime: command task #{k}: #{inspect(e, limit: 10)}")
          end
        end)
    end)

    :ok
  end

  @doc false
  def mod(st), do: st.o[:session] || Polianka.Session.Server
  @doc false
  def start_fun(o), do: o[:start] || (&Polianka.Session.Supervisor.start/1)
  @doc false
  def stop_fun(o), do: o[:stop] || (&Polianka.Session.Supervisor.stop/1)

  # The old session's stop, bounded at `access_stop_ms` (12 s: OTP already caps each child's shutdown at 5 s). A stop
  # still running at the bound is killed and reported as {:error, :stop_timeout}; the caller retries it. The daemon is
  # not reaped while the old session may still be talking to it.
  @access_stop_ms 12_000

  @doc false
  def stop_bounded(o, sid) do
    stop = stop_fun(o)
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> stop.(sid) end)

    case Task.yield(task, o[:access_stop_ms] || @access_stop_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} -> :ok
      {:exit, reason} -> raise "stop of #{sid} crashed: #{inspect(reason, limit: 5)}"
      nil -> {:error, :stop_timeout}
    end
  end

  @doc false
  def release_fun(o), do: o[:release] || (&Polianka.Session.Supervisor.finish/2)

  # A finished session's private sandbox tmp (<run>/tmp) goes once no live session uses its
  # run dir: reap the daemon first (its process must have exited), then delete, in a task.
  @doc false
  def clean_tmp_after(st, s, cause) do
    run = Launch.run_of(st, s)

    if st.o[:tmp_cleanup] != false and
         TmpCleanup.run_idle?(Launch.with_runs(st), run, Launch.default_run(st)) do
      reap = st.o[:reap] || (&H.reap/1)
      default = Launch.default_run(st)
      background(fn -> TmpCleanup.reap_and_clean(run, cause, default, fn -> Launch.with_runs(st) end, reap) end)
    end
  end

  # boot: runs whose sessions all finished before the restart
  @doc false
  def boot_tmp_sweep(st) do
    if st.o[:tmp_cleanup] != false do
      runs = TmpCleanup.idle_runs(Launch.with_runs(st), Launch.default_run(st))
      if runs != [], do: background(fn -> TmpCleanup.clean_all(runs, "boot sweep") end)
    end
  end

  @doc false
  def background(f) do
    Task.Supervisor.start_child(Polianka.Tasks, f)
  catch
    :exit, _ -> :ok
  end

  @doc false
  def publish(st, s, type, payload) do
    ev = %{"type" => type, "node" => s["id"], "payload" => payload}

    case st.o[:publish] do
      f when is_function(f, 3) ->
        f.(s["id"], s["topic"], ev)

      _ ->
        # :link_mod is the Polianka.EdgeLink.Adapter implementation (a Mox mock in tests)
        Polianka.Events.Sink.edge_publish(
          st.o[:link] || Polianka.EdgeLink.Client,
          s["id"],
          s["topic"],
          ev,
          st.o[:link_mod]
        )
    end
  end

  # every session row write lands here: the SessionTable owns the row, its ETS copy (the fast lane reads it)
  # and the debounced write to runtime.db
  @doc false
  def put(st, s) do
    sid = s["id"]
    Roots.reg_sid(sid)
    :ok = SessionTable.put(st.stab_pid, s)
    mirror_base(st)
  end

  @doc false
  def update(st, sid, attrs) do
    # merged inside the table process: a read here and a put later could lose a write made in between
    case SessionTable.merge(st.stab_pid, sid, attrs) do
      {:ok, _row} ->
        Roots.reg_sid(sid)
        # records lane B, switch "new": access / settings / autonomy written here are a wanted record
        Polianka.Records.Settings.row_written(st, sid, attrs)
        mirror_base(st)

      :missing ->
        st
    end
  end
end
