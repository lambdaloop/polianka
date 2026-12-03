defmodule Polianka.Edge.Runtime.EffortResend do
  @moduledoc """
  A relaunched jcode daemon can report its own default effort (medium on Opus 5.5) instead of the one the session
  keeps. A relaunch reaches the edge only as a `subagent.reconcile`, so the replay at boot never runs for it.

  Here the session's stored effort is sent again, once per reconcile, when jcode's first reports after it differ:

    * `seen(st, sid, :reconcile, nil)` arms the session (a time stamp on its row), unless a pick is queued
    * `seen(st, sid, :report, level)` compares jcode's reported level with the stored one: equal keeps the session
      armed (jcode may still report its default next), different sends the stored level once and disarms
    * `queued(st, sid)` marks a pick jcode has parked for its next request: it cancels a resend, since the stored
      level is then not what the user wants. The core row shows the parked pick as pending (`pick_queued`) until a
      report clears it

  The stored level is never changed. Blank stored levels are never sent. After one send the session is disarmed, so a
  level jcode clamps to another one cannot loop.
  """
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Models, Rpc}
  alias Polianka.Harness.H
  alias Polianka.Jcode.Effort
  import Polianka.Edge.Runtime.Mirror, only: [row: 2]

  # jcode's reports after a relaunch come within seconds; later ones are its own turns
  @window_ms 120_000

  @doc false
  def seen(st, sid, :reconcile, _level) do
    case row(st, sid) do
      %{"pick_queued" => true} -> st
      %{} -> Runtime.update(st, sid, %{"effort_armed_at" => now()})
      _ -> st
    end
  end

  def seen(st, sid, :report, level) do
    case row(st, sid) do
      %{"pick_queued" => true} = s -> unqueue(st, sid, s)
      %{"effort_armed_at" => at} = s when is_integer(at) -> report(st, s, at, level)
      _ -> st
    end
  end

  @doc false
  def queued(st, sid) do
    case row(st, sid) do
      %{} = s ->
        st = Runtime.update(st, sid, %{"pick_queued" => true, "effort_armed_at" => nil})
        # the core row shows the pick as pending until jcode runs it (the chip and the picker read it)
        Runtime.publish(st, s, "session.status", %{"pick_queued" => true})
        st

      _ ->
        st
    end
  end

  # jcode reported its level after a parked pick: the pick ran, so the mark goes from the edge and from the core row
  defp unqueue(st, sid, s) do
    st = Runtime.update(st, sid, %{"pick_queued" => nil, "effort_armed_at" => nil})
    Runtime.publish(st, s, "session.status", %{"pick_queued" => nil})
    st
  end

  defp report(st, s, at, level) do
    cond do
      now() - at > @window_ms -> disarm(st, s)
      not is_binary(level) -> st
      blank?(s["thinking"]) -> disarm(st, s)
      same?(s["thinking"], level) -> st
      true -> resend(disarm(st, s), s)
    end
  end

  defp disarm(st, s), do: Runtime.update(st, s["id"], %{"effort_armed_at" => nil})

  defp resend(st, s) do
    body = H.set_effort(Effort.wire(s["thinking"]))
    deadline = System.monotonic_time(:millisecond) + Polianka.Config.get(:restore_model_wait_ms)

    Runtime.run(st, fn ->
      res = Rpc.request_when_connected(Runtime.mod(st), s["id"], body, deadline)
      Models.log_effort(st, s, H.setting(body), "reconcile", Models.effort_outcome(res))
    end)

    st
  end

  defp same?(stored, reported), do: Effort.wire(stored) == Effort.wire(Effort.from_wire(reported))
  defp blank?(level), do: level in [nil, ""]
  defp now, do: System.os_time(:millisecond)
end
