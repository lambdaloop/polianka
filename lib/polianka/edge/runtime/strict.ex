defmodule Polianka.Edge.Runtime.Strict do
  @moduledoc """
  Strict P1 (flag `strict_no_autostart`): a topic's work starts only when Lili opens the topic from a jcode TUI.
  Nothing else starts or relaunches it. The pieces that live outside the lease itself:

    * `suggest/4` turns a restart nobody asked for (stale build, stale sandbox, shared daemon) into a
      `session.restart_suggested` event, once per session and reason, instead of a relaunch.
    * `clear/2` forgets the suggestion once the session was restarted on purpose.
    * `resume_lost/1` runs when the TUI attaches again: children whose daemon died while the topic was closed
      (status `lost`) resume then, and only then.

  With the flag off every function is a no-op or answers `false`, so today's behaviour is unchanged.
  """
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Mirror
  alias Polianka.Edge.Runtime.Sessions
  alias Polianka.Flags
  require Logger

  @doc "True when the strict flag is on for the topic."
  def on?(topic), do: Flags.on?(topic, :strict_no_autostart)

  @doc """
  Record that session `s` should be restarted for `reason` (an atom or string) and say why in `detail`.
  Returns the updated state. The event is published once per session and reason.
  """
  def suggest(st, s, reason, detail) do
    reason = to_string(reason)
    sid = s["id"]

    if Mirror.row(st, sid)["restart_suggested"] == reason do
      st
    else
      Logger.info("edge runtime: #{sid} restart suggested (#{reason}): #{detail}; not relaunching on its own")
      st = Runtime.update(st, sid, %{"restart_suggested" => reason})

      Runtime.publish(st, s, "session.restart_suggested", %{
        "node" => sid,
        "reason" => reason,
        "detail" => detail,
        "actor" => "system"
      })

      st
    end
  end

  @doc """
  A child in a shared daemon moves to its own home and sandbox once idle (an access restart). With the flag on it
  only suggests the move.
  """
  def rehome(st, s, run) do
    id = s["id"]

    if on?(s["topic"]) do
      suggest(st, s, "shared_daemon", "runs in a shared daemon (#{run}); restart it to move it to its own home")
    else
      Logger.warning("edge runtime: #{id} runs in a shared daemon (#{run}); moving it to its own home and sandbox")
      st = Runtime.update(st, id, %{"access_pending_restart" => true, "access_now" => nil, "access_boundary" => nil})
      Sessions.restart_when_idle(st, id)
    end
  end

  @doc "A live session whose sandbox no longer matches its access (never a relaunch nobody asked for): suggest the restart and do not look again for a day."
  def respec(st, s, cause) do
    st = suggest(st, s, "stale_sandbox", "sandbox differs from its access (#{cause}); restart it to apply")
    put_in(st.respec.seen[s["id"]], System.monotonic_time(:millisecond) + 86_400_000)
  end

  @doc "Forget the suggestion for a session that was restarted on purpose."
  def clear(st, sid) do
    case Mirror.row(st, sid) do
      %{"restart_suggested" => r} when not is_nil(r) -> Runtime.update(st, sid, %{"restart_suggested" => nil})
      _ -> st
    end
  end

  @doc """
  The TUI attached after the topic was down: resume the topic's errored children (a daemon that died while the
  topic was closed parks its session as `lost`). Runs off the edge process; managers are left to their own watchdog.
  """
  def resume_lost(st) do
    topic = st.topic

    if on?(topic) do
      m = Runtime.mod(st)

      ids =
        for {sid, s} <- Mirror.trows(st),
            s["status"] == "live",
            s["role"] not in ["manager", "root"],
            match?(%{status: :errored}, Answers.safe_info(m, sid)),
            do: sid

      if ids != [] do
        Logger.info("topic #{topic}: resuming #{length(ids)} lost session(s) (its jcode attached)")
        Runtime.run(st, fn -> Enum.each(ids, &safe_resume(m, &1)) end)
      end
    end

    st
  end

  defp safe_resume(m, sid) do
    m.resume(sid)
  catch
    kind, reason -> Logger.warning("edge runtime: resume of lost #{sid} failed: #{inspect({kind, reason})}")
  end
end
