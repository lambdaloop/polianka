defmodule Polianka.Watches.Hub.RecordsLink do
  @moduledoc """
  The hub's side of the records path (c14, records shadow and new mode). The hub never writes a seen half or a wake
  request; it keeps what its watches report and hands it to the watch reconciler:

    * `report/3`: a watch ended (or, new mode, raised a wake event). The report is kept until the reconciler acks it
      and the reconciler's runner is hinted with `{:enqueue, {"watch", id}}`.
    * `reports/2`, `ack/3`: the reconciler reads and acknowledges reports during its pass.
    * `tick/1` (hub tick): adopt watches armed before the switch (one `hub` wanted record each, reason `backfill`)
      and, new mode only, the c11 rule 4 backstop (one short wake per owner whose open watches raised no wake for
      2 h; shadow logs it, old mode has none). Out of new mode, pending new-mode wakes go to the old path once.

  Reports live in hub memory only: a hub restart loses them and the reconciler re-arms the watch, whose next check
  reports again; the wake request id is per version and verdict, so a repeated report wakes once.
  """

  require Logger

  alias Polianka.Records.Store
  alias Polianka.Watches.{Digest, Records}
  alias Polianka.Watches.Hub.Wakes

  @backstop_ms 2 * 3_600_000

  defp link(st), do: Map.get(st, :records_link) || %{reports: %{}, runner: nil, adopted: MapSet.new(), wakes: %{}}
  defp put(st, l), do: Map.put(st, :records_link, l)

  @doc "A watch report: keep it, note an owner wake, hint the reconciler."
  def report(st, id, rep) do
    l = link(st)
    l = %{l | reports: Map.update(l.reports, id, [rep], &(&1 ++ [rep]))}
    if is_pid(l.runner), do: hint(l.runner, id)
    st = put(st, l)
    if rep["wake"], do: woke(st, rep["owner"]), else: st
  end

  # the runner drops a hint for a key whose pass is running (the pass that armed a watch whose first check already
  # ended it): hint again a little later; the tick repeats hints for reports still unacked
  defp hint(runner, id) do
    send(runner, {:enqueue, {"watch", id}})
    Process.send_after(runner, {:enqueue, {"watch", id}}, 250)
  end

  @doc "Reports kept for watch `id`, oldest first."
  def reports(st, id), do: Map.get(link(st).reports, id, [])

  @doc """
  Drop the reports the reconciler wrote: `:all`, or the event reports at the given times. `mode` is the reconciler's
  mode for the pass: out of new mode it writes no wake request, so new-mode wakes are first handed to the old path.
  """
  def ack(st, id, what, "new"), do: ack(st, id, what)
  def ack(st, id, what, _mode), do: st |> hand_back([id]) |> ack(id, what)

  def ack(st, id, :all), do: put(st, Map.update!(link(st), :reports, &Map.delete(&1, id)))

  def ack(st, id, {:events, ats}) do
    l = link(st)
    left = Enum.reject(Map.get(l.reports, id, []), &(&1["kind"] == "event" and &1["at"] in ats))
    put(st, %{l | reports: if(left == [], do: Map.delete(l.reports, id), else: Map.put(l.reports, id, left))})
  end

  @doc "The reconciler's runner (hint target)."
  def runner(st, pid), do: put(st, %{link(st) | runner: pid})

  @doc "An owner got a wake (any channel): restarts its backstop clock."
  def woke(st, nil), do: st
  def woke(st, owner), do: put(st, %{link(st) | wakes: Map.put(link(st).wakes, owner, now(st))})

  @doc "Hub tick: adopt pre-switch watches, then the backstop."
  def tick(st) do
    rehint(st)
    {m, _, _} = mode = Records.mode(st.cfg)
    st = flipped(st, m)

    case mode do
      # old mode is the pre-records path: hand pending new-mode wakes back, keep nothing, no backstop
      {"old", _, _} -> st |> hand_back(Map.keys(link(st).reports)) |> put(%{link(st) | reports: %{}})
      {"new", store, topic} -> st |> adopt(store, topic) |> backstop("new", {store, topic})
      {m, store, topic} -> st |> hand_back(Map.keys(link(st).reports)) |> adopt(store, topic) |> backstop(m, nil)
    end
  catch
    # the store being down must not stop the hub tick
    :exit, _ -> st
  end

  # a flip out of new mode before the reconciler wrote a new-mode wake: the old path delivers it (hub wake), once. A
  # flip racing the reconciler's write can wake twice, never zero times.
  defp hand_back(st, ids) do
    Enum.reduce(ids, st, fn id, st ->
      l = link(st)
      reps = Map.get(l.reports, id, [])
      st = for %{"mode" => "new", "wake" => true} = r <- reps, reduce: st, do: (st -> old_wake(st, r))

      handed =
        Enum.map(reps, &if(&1["mode"] == "new", do: Map.merge(&1, %{"mode" => "handed", "wake" => false}), else: &1))

      if reps == [], do: st, else: put(st, %{link(st) | reports: Map.put(link(st).reports, id, handed)})
    end)
  end

  defp old_wake(st, %{"w" => w} = r) when is_map(w), do: Wakes.queue_wake(st, w, r["state"], r["digest"], nil, nil)
  defp old_wake(st, _), do: st

  # the hub saw the mode change: one pass per armed watch, so a rollback hands its records back now, not at the sweep
  defp flipped(st, m) do
    l = link(st)

    if Map.get(l, :mode, m) != m and is_pid(l.runner),
      do: for({id, _} <- st.armed, do: send(l.runner, {:enqueue, {"watch", id}}))

    put(st, Map.put(l, :mode, m))
  end

  # a hint that reached the runner while it ran the key's pass is dropped: repeat it for unacked reports
  defp rehint(st) do
    l = link(st)
    if is_pid(l.runner), do: for(id <- Map.keys(l.reports), do: hint(l.runner, id))
  end

  # watches armed before the topic left old mode have no wanted record: write one as `hub`, so the reconciler owns
  # them like any other (each id once per hub life)
  defp adopt(st, store, topic) do
    Enum.reduce(st.armed, st, fn {id, a}, st ->
      cond do
        MapSet.member?(link(st).adopted, id) or not is_map(a.w) ->
          st

        Store.get(store, "watch", id, "wanted") != nil ->
          put(st, %{link(st) | adopted: MapSet.put(link(st).adopted, id)})

        true ->
          spec = a.w["spec"] || %{}
          caller = %{owner: a.owner, node: a.owner, watch_id: id}
          f = Records.want_fields(topic, spec, caller, Records.deadline(spec, now(st)))
          Store.want(store, "hub", "watch", id, Map.put(f, :reason, "backfill"))
          put(st, %{link(st) | adopted: MapSet.put(link(st).adopted, id)})
      end
    end)
  end

  # c11 rule 4: an owner with open watches and no wake for 2 h gets one short wake listing each watch
  defp backstop(st, mode, rec) do
    t = now(st)
    every = Map.get(st.cfg, :backstop_ms, @backstop_ms)

    open =
      st.armed
      |> Enum.filter(fn {_, a} -> is_map(a.w) and is_binary(a.owner) end)
      |> Enum.group_by(fn {_, a} -> a.owner end, fn {_, a} -> a.w end)

    l = link(st)
    # an owner first seen with open watches starts its clock now; owners with none drop out
    wakes = Map.new(open, fn {o, _} -> {o, Map.get(l.wakes, o, t)} end)
    st = put(st, %{l | wakes: wakes})

    Enum.reduce(open, st, fn {owner, ws}, st ->
      if t - wakes[owner] >= every, do: backstop_wake(st, mode, rec, owner, ws, t), else: st
    end)
  end

  # new mode: one D2 wake request. Shadow: computed and logged only (the old path has no backstop and wakes the
  # session itself), the clock restarts as if it had woken.
  defp backstop_wake(st, "new", {store, topic}, owner, ws, t) do
    text = Digest.backstop_text(ws, t, st.cfg.owner_name.(owner))
    wid = "watch:backstop:#{owner}:#{t}"
    rep = %{"owner" => owner, "name" => "backstop", "state" => "backstop", "reason" => "no wake for 2 h"}
    Records.request_wake(store, topic, wid, "backstop", Map.merge(rep, %{"digest" => text, "note" => nil}))
    woke(st, owner)
  end

  defp backstop_wake(st, _shadow, _, owner, ws, _t) do
    Logger.info("watch backstop (shadow, no wake): #{owner} has #{length(ws)} open watch(es) and no wake for 2 h")
    woke(st, owner)
  end

  defp now(st), do: st.cfg.now.()
end
