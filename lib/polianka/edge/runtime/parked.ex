defmodule Polianka.Edge.Runtime.Parked do
  @moduledoc """
  Text for a session that cannot take it yet (Lili stopped it, the topic is on hold, its sandbox restarts, it is
  still launching or paused) waits in the session's command queue instead of on its row (step 06): `park/3` queues
  a delivery whose send answers `{:error, :held}` until the session is ready, the queue then keeps it parked
  (no attempt counted, order kept) until `release/1` says the session may take it. The send runs on the owning
  topic edge (`{:parked_send, sid, text}`), which checks `ready?/2` and sends through `Sessions.flush_one/4`
  (a confirmed, command-id carrying message).

  Parked text lives in the queue process, not in the row: a node restart drops it (it was a row list before).
  """
  require Logger
  alias Polianka.Commands.Queue
  alias Polianka.Edge.{Delivery, Router}
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Sessions
  import Polianka.Edge.Runtime.Mirror, only: [row: 2]

  # a held session can stay held for days: the queue's default deadline (minutes) would drop the text
  @deadline_ms :timer.hours(24 * 7)

  @doc "Queue `text` for `sid`; it goes out, in order, once `release/1` finds the session ready."
  @spec park(map, String.t(), term) :: map
  def park(st, sid, text) when is_binary(text) and text != "" do
    inst = st.inst
    send = fn -> Router.call(inst, {:sid, sid}, {:parked_send, sid, text}, Runtime.call_ms()) end

    case Delivery.deliver(sid, send, deadline_ms: @deadline_ms, on_fail: &failed(sid, &1)) do
      :ok ->
        :ok

      :no_supervisor ->
        if ready?(st, sid),
          do: Sessions.flush_one(st, sid, Runtime.mod(st), text),
          else: Logger.warning("edge runtime: no command queue, held text for #{sid} dropped")
    end

    st
  end

  def park(st, _, _), do: st

  @doc "The session may take its parked text now: the queue retries it (still not ready: it parks again)."
  @spec release(String.t()) :: :ok | nil
  def release(sid), do: Queue.release("session:" <> sid, sid)

  @doc "Release when the session is ready (a hold ended, a launch or restart is over); returns `st`."
  @spec release_ready(map, String.t()) :: map
  def release_ready(st, sid) do
    if ready?(st, sid), do: release(sid)
    st
  end

  @doc "A live session that is neither held nor waiting for its sandbox restart."
  @spec ready?(map, String.t()) :: boolean
  def ready?(st, sid) do
    case row(st, sid) do
      %{"status" => "live"} = s -> s["access_pending_restart"] != true and not Sessions.held?(st, sid)
      _ -> false
    end
  end

  @doc false
  # on the topic edge: send the parked text now, or answer `{:error, :held}` (the queue parks it)
  def send_now(st, sid, text) do
    if ready?(st, sid) do
      Sessions.flush_one(st, sid, Runtime.mod(st), text)
      {:reply, :ok, st}
    else
      {:reply, {:error, :held}, st}
    end
  end

  defp failed(sid, cause),
    do: Logger.warning("edge runtime: parked text for #{sid} not delivered: #{inspect(cause, limit: 5)}")
end
