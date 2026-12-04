defmodule Polianka.Edge.TopicEdge.Casts do
  @moduledoc """
  The asynchronous messages a topic edge gets from its sessions and hosts (step 10): host callbacks, turn bookkeeping, async commands, view refresh.
  """
  require Logger
  alias Polianka.Edge.Handoff
  alias Polianka.Edge.Runtime.{Answers, Cmd, Models, Notes, Roots, Sessions, Stale}
  alias Polianka.Edge.TopicEdge.Host
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Ops
  import Polianka.Edge.Runtime.Util

  @view_refresh_ms 2_000

  @doc false
  def cast(msg, st), do: do_cast(msg, st)

  defp do_cast({:host_publish, sid, type, payload, takeaway}, st) do
    s = row(st, sid) || %{"id" => sid}
    payload = if takeaway && is_map(payload), do: Map.put_new(payload, "takeaway", takeaway), else: payload
    publish(st, s, type, payload)
    {:noreply, st}
  end

  # B-effort: a relaunched jcode daemon may report its default effort; the stored one is sent again, once

  # jcode reported its own model or level (Fanout.adopt_run): the stored row takes it, so a restart replays what runs
  defp do_cast({:host_adopt, sid, attrs}, st) do
    if row(st, sid), do: {:noreply, update(st, sid, attrs)}, else: {:noreply, st}
  end

  # a session connected: what jcode restored (its saved session or its config default) is checked against the row as it
  # is now, before any request of the new connection is adopted into it (casts arrive in order). A starting session is
  # left to its launch restore.
  defp do_cast({:host_connected, sid, _how}, st) do
    case row(st, sid) do
      %{"status" => s} = r when s != "starting" ->
        want = Map.take(r, ["model", "thinking", "picked_at"])
        m = mod(st)
        Task.Supervisor.start_child(Polianka.Tasks, fn -> Models.reassert(st, m, sid, want) end)

      _ ->
        :ok
    end

    {:noreply, st}
  end

  defp do_cast({:host_note, sid, text, wake?}, st) do
    if Roots.live?(st, sid) and Sessions.held?(st, sid) and wake? do
      {:noreply, Sessions.hold_input(st, sid, text, true)}
    else
      Host.host_note(st, mod(st), sid, text, wake?)
    end
  end

  # B63/B68: an action with restart_root ended well; the topic's manager relaunches once
  # (a relaunch already pending for it absorbs this one)
  defp do_cast({:host_relaunch_root, sid, why}, st) do
    topic = (row(st, sid) || %{})["topic"]

    case is_binary(topic) && Roots.manager_of(st, topic) do
      %{"access_pending_restart" => true} -> {:noreply, st}
      %{} = s -> {:noreply, elem(Stale.relaunch_manager(st, s, "action", why), 1)}
      _ -> {:noreply, st}
    end
  end

  defp do_cast({:review_settled, sid, outcome}, st), do: {:noreply, Roots.review_settled(st, sid, outcome)}
  # C17 (TS children.ts agent_start): the session ran a turn; a lost session can no longer restart afresh
  defp do_cast({:turn_started, sid}, st), do: {:noreply, turn_started(st, sid)}

  defp do_cast(msg, st), do: do_cast_2(msg, st)

  defp turn_started(st, sid) do
    case row(st, sid) do
      %{"first_turn_at" => t, "in_turn" => true} when is_binary(t) ->
        st

      %{"first_turn_at" => t} when is_binary(t) ->
        update(st, sid, %{"in_turn" => true})

      %{} ->
        update(st, sid, %{"first_turn_at" => DateTime.utc_now() |> DateTime.to_iso8601(), "in_turn" => true})

      _ ->
        st
    end
  end

  # C29 (TS studiort.ts end): the studio turn's record + changed-files chip
  defp do_cast_2({:turn_ended, sid}, st) do
    st = Answers.handoff_step(st, sid, &Handoff.settled/1)
    st = if row(st, sid), do: st |> update(sid, %{"in_turn" => false}) |> Notes.drain_notes(sid), else: st
    studio_turn_ended(sid, st)
  end

  # the snapshot of a checkpoint asked for at the first edit; dropped when that turn already ended
  defp do_cast_2({:studio_opened, sid, open}, st) do
    case row(st, sid) do
      %{"studio_open" => "pending"} -> {:noreply, update(st, sid, %{"studio_open" => open})}
      _ -> {:noreply, st}
    end
  end

  # C39 (TS children.refreshWork): what lives only in the host (running jobs / sub-agents), kept in the registry
  defp do_cast_2({:work, sid, rt}, st) do
    with %{} = s <- row(st, sid), %{} = w <- Polianka.Tools.SessionStatus.work(s, rt) do
      {:noreply, update(st, sid, %{"work" => w})}
    else
      _ -> {:noreply, st}
    end
  end

  # a command whose caller timed out waiting for this process (see timed_out/2)
  defp do_cast_2({:cmd_async, cmd}, st) when is_map(cmd) do
    cmd = Map.put(cmd, "_defer", true)
    {_reply, st} = Cmd.timed(Cmd.cmd_label(cmd), Cmd.cmd_caller(cmd), fn -> Cmd.apply_guarded(cmd, st) end)
    inflight(st.mirror, cmd, :dec, st.topic)
    {:noreply, st}
  end

  # bookkeeping for a message the caller-side fast lane already delivered (see fast_deliver/3)
  defp do_cast_2({:fast_book, sid, r, cid}, st) do
    case row(st, sid) do
      %{} = s -> {:noreply, Sessions.input_book(st, s, r, cid)}
      _ -> {:noreply, st}
    end
  end

  defp do_cast_2(msg, st), do: do_cast_3(msg, st)

  # a manager's cached view went stale: rebuild it in a task (never in this process), one at a time per topic
  defp do_cast_3({:view_refresh, topic}, st) do
    root = st.roots[topic]

    if is_pid(root) and not MapSet.member?(st.view_busy, topic) do
      children = root_children(st, topic)
      tab = st.mirror
      me = self()

      run(st, fn ->
        try do
          case Polianka.Root.Server.root_view(root, children, @view_refresh_ms) do
            view when is_map(view) -> mput(tab, {:view, topic}, {view, now()})
            _ -> :ok
          end
        catch
          kind, reason -> Logger.debug("edge runtime: view refresh of #{topic}: #{kind} #{inspect(reason, limit: 4)}")
        after
          GenServer.cast(me, {:view_done, topic})
        end
      end)

      {:noreply, %{st | view_busy: MapSet.put(st.view_busy, topic)}}
    else
      {:noreply, st}
    end
  end

  defp do_cast_3({:view_done, topic}, st), do: {:noreply, %{st | view_busy: MapSet.delete(st.view_busy, topic)}}

  defp do_cast_3({:harness_cursor, sid, seq, epoch}, st),
    do: {:noreply, if(row(st, sid), do: update(st, sid, %{"last_seq" => seq, "daemon_epoch" => epoch}), else: st)}

  defp do_cast_3(_m, st), do: {:noreply, st}

  defp studio_turn_ended(sid, st) do
    me = self()

    case row(st, sid) do
      %{"studio_open" => %{} = open, "cwd" => cwd} = s when is_binary(cwd) ->
        background(fn -> finish_studio_turn(me, sid, s["name"] || sid, cwd, open) end)
        {:noreply, update(st, sid, %{"studio_open" => nil})}

      %{"studio_open" => "pending"} ->
        {:noreply, update(st, sid, %{"studio_open" => nil})}

      _ ->
        {:noreply, st}
    end
  end

  defp finish_studio_turn(parent, sid, name, cwd, open) do
    case Polianka.Safe.run(:studio_turn_finish, fn -> Polianka.Studio.Turns.finish(cwd, sid, open) end, nil) do
      %{} = t -> send(parent, {:studio_turn, sid, name, t})
      _ -> :ok
    end
  end
end
