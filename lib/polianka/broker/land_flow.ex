defmodule Polianka.Broker.LandFlow do
  @moduledoc """
  The broker's side of an own-branch land (`Polianka.Broker.Land` does the git work): the context a run gets, the
  land state that rides on the request record, and the level 3 nudge.

  Level 2 (the session's one message) goes out through the normal delivery in `Broker.finish`. Level 3: a failed
  land that the session does not act on within `:land_nudge_ms`, or that fails again and again, wakes the manager
  once with the session name and the shas.
  """

  alias Polianka.Broker.Capture
  alias Polianka.Broker.Confine
  alias Polianka.Broker.Land

  @doc "What `Land` needs around an own-branch merge: the event sink, the sandboxed runner and the switches."
  def ctx(st, exec, timeout, rec) do
    sh = fn argv, cwd, paths, tmo ->
      Capture.start()

      r =
        exec.(Confine.bwrap_argv(%{"argv" => argv, "cwd" => cwd, "paths" => paths, "class" => nil}), %{
          cwd: cwd,
          timeout_ms: tmo,
          on_output: &Capture.keep/1,
          env: nil
        })

      {r[:code], Capture.output(r, tmo)}
    end

    ctx = %{
      emit: st.emit,
      sh: sh,
      auto: Polianka.Config.get(:land_auto_restamp) != false,
      gate_ms: Polianka.Config.get(:land_gate_ms),
      merge_ms: timeout
    }

    if Land.own_merge?(rec), do: Land.started(rec, ctx)
    ctx
  end

  @doc "The run's result after `Land.settle` (own-branch merges only)."
  def settle(rec, res, ctx), do: if(Land.own_merge?(rec), do: Land.settle(rec, res, ctx), else: res)

  @doc "`Land.settle` found main had moved (or git refused): its state and message ride on the record."
  def fields(rec, %{land: land} = res) when is_map(land) do
    rec = Map.put(rec, "land", land)
    if is_binary(res[:text]), do: put_in(rec, ["result", "text"], res.text), else: rec
  end

  def fields(rec, _res), do: rec

  @doc "After the session got its message: arm the nudge for a failed land, or nudge at once on repeated failure."
  def follow(st, %{"land" => %{"state" => "failed"}} = rec, put) do
    if Land.failures(st.recs, rec) >= Land.stuck_after() do
      nudge(st, rec, "failed #{Land.stuck_after()} times in a row", put)
    else
      arm(st, rec)
    end
  end

  def follow(st, _rec, _put), do: st

  @doc "Start the nudge timer of a failed land the session has not been nudged about; returns the state."
  def arm(st, %{"land" => %{"state" => "failed"} = land} = rec) do
    if land["nudged"] != true,
      do: Process.send_after(self(), {:land_nudge, rec["id"]}, Polianka.Config.get(:land_nudge_ms))

    st
  end

  def arm(st, _rec), do: st

  @doc "The broker's `handle_info` for the nudge timer; any other message is ignored."
  def info({:land_nudge, id}, st, put) do
    with %{} = rec <- st.recs[id], true <- Land.unresolved?(rec) do
      mins = div(Polianka.Config.get(:land_nudge_ms), 60_000)
      {:noreply, nudge(st, rec, "is still not on main #{mins} min after the session was told", put)}
    else
      _ -> {:noreply, st}
    end
  end

  def info(_msg, st, _put), do: {:noreply, st}

  defp nudge(st, rec, why, put) do
    Land.stuck_event(rec, why, %{emit: st.emit})
    put.(st, put_in(rec, ["land", "nudged"], true))
  end
end
