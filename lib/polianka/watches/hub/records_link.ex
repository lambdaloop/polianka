defmodule Polianka.Watches.Hub.RecordsLink do
  @moduledoc """
  The hub's side of the records path (c14). The hub never writes a seen half or a wake request; it keeps what its
  watches report and hands it to the watch reconciler:

    * `report/3`: a watch ended (or raised a wake event). The report is kept until the reconciler acks it and the
      reconciler's runner is hinted with `{:enqueue, {"watch", id}}`.
    * `reports/2`, `ack/3`: the reconciler reads and acknowledges reports during its pass.
    * `tick/1` (hub tick): adopt watches armed with no wanted record (one `hub` wanted record each, reason
      `backfill`) and the c11 rule 4 backstop (one short wake per owner whose open watches raised no wake for 2 h).
      A hub without a records store does neither.

  Reports live in hub memory only: a hub restart loses them and the reconciler re-arms the watch, whose next check
  reports again; the wake request id is per version and verdict, so a repeated report wakes once.
  """

  alias Polianka.Records.Store
  alias Polianka.Watches.{Digest, Records}

  @backstop_ms 2 * 3_600_000
  @backstop_repeat_ms 12 * 3_600_000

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

  @doc "Drop the reports the reconciler wrote: `:all`, or the event reports at the given times."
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

  def woke(st, owner) do
    l = link(st)
    put(st, Map.merge(l, %{wakes: Map.put(l.wakes, owner, now(st)), backstopped: Map.delete(backstopped(l), owner)}))
  end

  # owner => {open watch ids, at} of its last backstop wake (absent in links kept from before it existed)
  defp backstopped(l), do: Map.get(l, :backstopped, %{})

  @doc "Hub tick: adopt watches with no wanted record, then the backstop."
  def tick(st) do
    rehint(st)

    case Records.store(st.cfg) do
      nil -> st
      {store, topic} -> st |> adopt(store, topic) |> backstop(store, topic)
    end
  catch
    # the store being down must not stop the hub tick
    :exit, _ -> st
  end

  # a hint that reached the runner while it ran the key's pass is dropped: repeat it for unacked reports
  defp rehint(st) do
    l = link(st)
    if is_pid(l.runner), do: for(id <- Map.keys(l.reports), do: hint(l.runner, id))
  end

  # watches armed with no wanted record (before records, or when a record write failed): write one as `hub`, so the
  # reconciler owns them like any other (each id once per hub life)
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
  defp backstop(st, store, topic) do
    t = now(st)
    every = Map.get(st.cfg, :backstop_ms, @backstop_ms)

    open =
      st.armed
      |> Enum.filter(fn {_, a} -> is_map(a.w) and is_binary(a.owner) end)
      |> Enum.group_by(fn {_, a} -> a.owner end, fn {_, a} -> a.w end)

    l = link(st)
    # an owner first seen with open watches starts its clock now; owners with none drop out
    wakes = Map.new(open, fn {o, _} -> {o, Map.get(l.wakes, o, t)} end)
    st = put(st, Map.merge(l, %{wakes: wakes, backstopped: Map.take(backstopped(l), Map.keys(open))}))

    Enum.reduce(open, st, fn {owner, ws}, st ->
      if t - wakes[owner] >= every and backstop_due?(st, owner, ws, t),
        do: backstop_wake(st, store, topic, owner, ws, t),
        else: st
    end)
  end

  # The same open watches with no wake in between get their backstop again only after 12 h: a backstop wake
  # usually lands on an expired prompt cache, and repeating an unchanged list every 2 h cost a full turn each time.
  defp backstop_due?(st, owner, ws, t) do
    case backstopped(link(st))[owner] do
      {ids, at} -> ids != watch_ids(ws) or t - at >= Map.get(st.cfg, :backstop_repeat_ms, @backstop_repeat_ms)
      nil -> true
    end
  end

  defp watch_ids(ws), do: ws |> Enum.map(& &1["id"]) |> Enum.sort()

  # one D2 wake request
  defp backstop_wake(st, store, topic, owner, ws, t) do
    text = Digest.backstop_text(ws, t, st.cfg.owner_name.(owner))
    wid = "watch:backstop:#{owner}:#{t}"
    rep = %{"owner" => owner, "name" => "backstop", "state" => "backstop", "reason" => "no wake for 2 h"}
    Records.request_wake(store, topic, wid, "backstop", Map.merge(rep, %{"digest" => text, "note" => nil}))
    st = woke(st, owner)
    l = link(st)
    put(st, Map.put(l, :backstopped, Map.put(backstopped(l), owner, {watch_ids(ws), t})))
  end

  defp now(st), do: st.cfg.now.()
end
