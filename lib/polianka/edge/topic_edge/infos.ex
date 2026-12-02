defmodule Polianka.Edge.TopicEdge.Infos do
  @moduledoc """
  The messages a topic edge gets from its own processes (step 10): io results, exits of its root and hosts, restarts, ticks and probe results.
  """
  require Logger
  alias Polianka.Edge.Runtime.{Cmd, Restarts, Roots, Sessions, Stale}
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Ops

  @live ~w(starting live)

  @doc false
  def info(msg, st), do: do_info(msg, st)

  defp do_info({:studio_turn, sid, name, t}, st) do
    if s = row(st, sid) do
      n = length(t["files"])

      publish(
        st,
        s,
        "studio.turn",
        Map.put(t, "takeaway", "#{name}: #{n} file(s) changed +#{t["added"]} −#{t["deleted"]}")
      )
    end

    {:noreply, st}
  end

  # credo:disable-for-next-line
  defp do_info({:spawned, sid, attrs}, st) do
    # paused/stopped while it was starting: that wins over the late "live"
    attrs =
      if attrs["status"] == "live" and get_in(row(st, sid), ["status"]) in ["paused", "stopped", "complete", "archived"],
        do: Map.delete(attrs, "status"),
        else: attrs

    st = update(st, sid, attrs)
    s = row(st, sid)
    # live is not yet connected: the session server publishes its state on connect (its "starting" came with
    # the spawn or adopt).
    # No status is published here: it could land after that connect and leave the row stuck at "starting"
    if s && attrs["status"] == "live", do: Roots.attached(st, s)

    if s && attrs["status"] == "failed",
      do: publish(st, s, "session.status", %{"status" => "errored", "status_detail" => attrs["error"]})

    {:noreply, st}
  end

  defp do_info(msg, st), do: do_info_2(msg, st)

  defp do_info_2(msg, st) when is_tuple(msg) and elem(msg, 0) in [:io_done, :io_deadline, :DOWN, :io_boot],
    do: {:noreply, Roots.io_info(msg, st)}

  # a topic root died: start it again from its saved state (unconfirmed manager messages are re-sent)
  defp do_info_2({:EXIT, pid, reason}, st) do
    case Enum.find(st.roots, fn {_, p} -> p == pid end) do
      {topic, _} ->
        {:noreply, Stale.root_died(%{st | roots: Map.delete(st.roots, topic)}, topic, reason)}

      nil ->
        case Enum.find(st.hosts, fn {_, p} -> p == pid end) do
          {topic, _} -> {:noreply, Roots.hosts_died(%{st | hosts: Map.delete(st.hosts, topic)}, topic, reason)}
          nil -> {:noreply, st}
        end
    end
  end

  defp do_info_2(msg, st), do: do_info_2_2(msg, st)

  defp do_info_2_2({:restart_hosts, topic}, st), do: {:noreply, restart_hosts(st, topic)}
  defp do_info_2_2({:restart_root, topic}, st), do: {:noreply, restart_root(st, topic)}

  defp do_info_2_2({:access_restart, sid}, st), do: {:noreply, Restarts.access_restart(st, sid)}
  defp do_info_2_2({:access_boundary_hit, sid}, st), do: {:noreply, Sessions.boundary_hit(st, sid)}
  defp do_info_2_2({:access_restart_idle, sid}, st), do: {:noreply, Sessions.idle_fallback(st, sid)}
  # the relaunch of a session whose launch is still in flight waits for it (see access_restart/3)
  defp do_info_2_2({:access_restart, sid, deadline}, st), do: {:noreply, Restarts.access_restart(st, sid, deadline)}
  defp do_info_2_2({:finalize_complete, sid}, st), do: {:noreply, Sessions.finalize_pending(st, sid)}
  defp do_info_2_2({:stop_done, sid}, st), do: {:noreply, Sessions.stop_done(st, sid)}
  defp do_info_2_2({:root_handler, kind, ask, ans}, st), do: {:noreply, Restarts.apply_root_handler(st, kind, ask, ans)}

  defp do_info_2_2(:root_watch, st) do
    st = Cmd.timed("tick root_watch", "timer", fn -> Roots.root_watch(st) end)
    st = Cmd.timed("tick rehome_shared", "timer", fn -> Restarts.rehome_shared(st) end)
    st = Cmd.timed("tick respec_live", "timer", fn -> Restarts.respec_live(st) end)
    Polianka.Edge.Runtime.Ops.run(st, fn -> Polianka.Edge.Runtime.AccessWake.sweep(st.topic) end)
    {:noreply, rearm_stale(st)}
  end

  defp do_info_2_2({:resume_closed, sid}, st), do: {:noreply, resume_closed(st, sid)}

  defp do_info_2_2(msg, st), do: do_info_3(msg, st)

  defp restart_hosts(st, topic) do
    Enum.find_value(
      Map.values(trows(st)),
      st,
      &(&1["topic"] == topic && &1["role"] in ["manager", "root"] && &1["status"] in @live &&
          Roots.ensure_hosts(st, &1))
    )
  end

  defp restart_root(st, topic) do
    Enum.find_value(
      Map.values(trows(st)),
      st,
      &(&1["topic"] == topic && &1["role"] in ["manager", "root"] && Roots.ensure_root(st, &1))
    )
  end

  defp resume_closed(st, sid) do
    case row(st, sid) do
      %{"status" => "paused", "status_reason" => "manager_close"} = s ->
        Logger.info("edge runtime: #{sid} resumes (its manager reopened)")
        {_, st} = Sessions.do_resume(sid, s, st)
        st

      _ ->
        st
    end
  end

  defp do_info_3({:root_looks, looks}, st), do: {:noreply, Roots.apply_root_looks(st, looks)}
  defp do_info_3({:rehome_looks, looks}, st), do: {:noreply, Restarts.apply_rehome_looks(st, looks)}

  # the build probe of every live session (builds_watch/1): kept for relaunch_stale's dry run and health
  defp do_info_3({:builds_looks, snap}, st) do
    topics = st.topic_stale
    st = %{st | builds: snap, builds_at: System.os_time(:second), builds_probing: nil, topic_stale: MapSet.new()}

    # a manager restart or resume that came before the first probe queues its topic's children now
    {:noreply, Enum.reduce(topics, st, fn topic, acc -> Stale.queue_topic_stale(acc, topic) end)}
  end

  defp do_info_3({:respec_done, ref}, st) do
    {:noreply, if(st.respec.busy == ref, do: put_in(st.respec.busy, nil), else: st)}
  end

  defp do_info_3(msg, st), do: do_info_3_2(msg, st)

  # a live child whose sandbox spec no longer matches its access (a grant, or sandbox code changed by a
  # hot load) is relaunched at its next tool call (respec_live/1)
  defp do_info_3_2({:respec_stale, sid, cause}, st) do
    case row(st, sid) do
      %{"status" => "live"} = s ->
        done = st.respec.done

        cond do
          s["access_pending_restart"] == true ->
            {:noreply, st}

          # the same mismatch right after a relaunch for it: the compare is wrong, not the sandbox;
          # never loop relaunching a working session
          Map.get(done, sid) == cause ->
            Logger.warning(
              "edge runtime: #{sid} sandbox still differs after a relaunch (#{cause}); not relaunching again"
            )

            {:noreply, put_in(st.respec.seen[sid], System.monotonic_time(:millisecond) + 86_400_000)}

          true ->
            Logger.info(
              "edge runtime: #{sid} sandbox is stale (#{cause}); relaunching its daemon at the next tool call"
            )

            st = put_in(st.respec.done[sid], cause)
            st = put_in(st.respec.seen[sid], System.monotonic_time(:millisecond))
            # nobody asked for this relaunch: it waits until the session is idle (no turn, no background
            # task), never cutting a running turn or tool (access-v2-fix shape 2)
            st = update(st, sid, %{"access_pending_restart" => true, "access_now" => nil, "access_boundary" => nil})
            {:noreply, Sessions.restart_when_idle(st, sid)}
        end

      _ ->
        {:noreply, st}
    end
  end

  defp do_info_3_2(msg, st), do: do_info_4(msg, st)

  defp do_info_4(_m, st), do: {:noreply, st}

  @stale_reasons ["stale_build", "topic_restart", "manager_close"]

  # A session queued for a stale-build relaunch keeps access_pending_restart/restart_reason in its saved state, but
  # the task that waits for its run lives only as long as the edge process. After a restart or a reload that
  # replaced the process, the flags remain with no waiter, so every tick queues a waiter for each such session.
  @doc false
  def rearm_stale(st) do
    pending =
      for {sid, s} <- trows(st),
          s["status"] in @live and s["access_pending_restart"] == true and s["restart_reason"] in @stale_reasons,
          do: sid

    waiters = MapSet.intersection(Map.get(st, :stale_waiters, MapSet.new()), MapSet.new(pending))
    st = Map.put(st, :stale_waiters, waiters)

    Enum.reduce(pending, st, fn sid, acc ->
      if MapSet.member?(waiters, sid) do
        acc
      else
        Logger.info("edge runtime: #{sid} was queued for a stale build with no waiter, queueing one")
        Sessions.restart_when_idle(acc, sid)
      end
    end)
  end
end
