defmodule Polianka.Watches.Hub.Wakes do
  @moduledoc false
  # The per-owner wake batches of the watches hub and their commands in the topic's `Polianka.Commands.Queue`.
  # Every function takes the hub state map and returns it.
  require Logger
  alias Polianka.Commands.{Queue, Shadow}
  alias Polianka.Watches.{Core, Restore, Wake, WakeRows}
  import Polianka.Watches.Hub.Util, only: [emit: 5, now: 1]

  # open wake commands of the previous Hub (or node): the queue knows them by id, so this never sends one twice.
  # Batches that were waiting on the old Hub's timers go out again now.
  @doc false
  def reopen(st, saved) do
    st = Enum.reduce(WakeRows.load(st.cfg), st, fn {cmd, owner, items}, st -> submit(st, cmd, owner, items) end)
    Enum.reduce(Map.get(saved, :wake_buf, %{}), st, fn {owner, items}, st -> buffer(st, owner, items) end)
  end

  @doc false
  def queue_wake(st, w, kind, digest, pid, wid) do
    {res_owner, reason} = resolve_owner(st, w)
    {w, note} = if res_owner != w["owner"], do: reown(st, w, res_owner, reason, pid), else: {w, nil}

    text = Core.wake_text(w, kind, digest, note, st.guards[w["spec"]["guard"]], now(st), st.cfg.owner_name.(w["owner"]))
    st = if st.armed[w["id"]], do: put_in(st.armed[w["id"]].owner, w["owner"]), else: st
    buffer(st, w["owner"], [%{id: w["id"], kind: kind, text: text, w: w, at: Core.iso(now(st)), wid: wid}])
  end

  defp resolve_owner(st, w) do
    st.cfg.resolve_owner.(w["owner"])
  catch
    _, _ -> {w["owner"], nil}
  end

  defp reown(st, w, res_owner, reason, pid) do
    h = %{"owner" => w["owner"], "at" => Core.iso(now(st)), "reason" => reason || "stopped"}
    note = "(re-owned: original owner #{st.cfg.owner_name.(w["owner"])} #{reason || "stopped"})"

    w =
      w
      |> Map.update!("owner_history", &(&1 ++ [h]))
      |> Map.put("owner", res_owner)
      |> put_in(["spec", "owner"], res_owner)

    emit(st, "watch.registered", w["owner"], w, nil)
    if pid, do: send(pid, {:reowned, w})
    {w, note}
  end

  # a paused topic (archived) keeps its wakes in the buffer until it is resumed
  @doc false
  def flush(%{paused: true} = st, _owner), do: st

  def flush(st, owner) do
    {buf, rest} = Map.pop(st.wake_buf, owner)
    st = %{st | wake_buf: rest}
    if buf && buf.items != [], do: send_wake(st, owner, buf.items), else: st
  end

  @doc false
  def flush_all(st), do: Enum.reduce(Map.keys(st.wake_buf), st, &flush(&2, &1))

  defp outbox?(i), do: Restore.outbox?(i)

  # outbox rows (created by the watch.event that carried the wake) move to delivered or held
  defp mark(st, owner, items, state) do
    case for(i <- items, outbox?(i), do: i.wid) |> Enum.uniq() do
      [] ->
        st

      wids ->
        emit(
          st,
          "watch.event",
          owner,
          %{"watch" => hd(items).id, "kind" => "wake", "wakes" => wids, "state" => state},
          "watch wakes #{state} (#{length(wids)})"
        )

        st
    end
  end

  # a flushed batch: its row is written first (the open command survives a restart), then it is queued
  defp send_wake(st, owner, items) do
    {items, text, details, steer} = Wake.compose(items, &Core.wake_order/1)
    {cmd, _} = Wake.build(st.cfg, owner, items, {text, details, steer}, st.name)
    WakeRows.save(st.cfg, cmd, owner, items)
    clear_legacy(st, owner, items)
    command_row(st, "command.created", owner, Shadow.created(Map.put(cmd, "status", "queued")))
    submit(st, cmd, owner, items)
  end

  # the wake command is a row of the topic's command log too (`command.*` events), so the commands view and the
  # bubble parity see it like any other command. The queue, not the topic, owns its delivery: the row starts queued
  # and says held while the owner is away.
  defp command_row(st, type, owner, payload), do: emit(st, type, owner, payload, nil)

  # the queue treats a known command id as the same command: only its reply address moves
  defp submit(st, cmd, owner, items) do
    ms = Map.get(st.cfg, :wake_timeout_ms, 30_000)
    Queue.submit(st.cfg.topic, Wake.item(cmd, st.cfg.wake, st.name, ms))
    %{st | wakes: Map.put(st.wakes, cmd["id"], %{owner: owner, items: items, cmd: cmd})}
  end

  # a queue that crashed lost its items: the open commands go in again
  def resubmit(st) do
    Enum.reduce(st.wakes, st, fn
      {_, %{cmd: cmd, owner: o, items: is}}, st -> submit(st, cmd, o, is)
      _, st -> st
    end)
  end

  defp clear_legacy(st, owner, items) do
    for i <- Enum.uniq_by(items, & &1.id), i[:legacy] do
      if a = st.armed[i.id],
        do: send(a.pid, :reannounce),
        else: emit(st, "watch.registered", owner, Map.delete(i.w, "held_wakes"), nil)
    end
  end

  # the queue's final answer for a wake command: delivered, or dead/expired after its 24 h
  def cmd_done(st, id, ok, final \\ nil) do
    case Map.pop(st.wakes, id) do
      {nil, _} ->
        st

      {wk, wakes} ->
        WakeRows.drop(st.cfg, id)
        st = %{st | wakes: wakes}
        result_row(st, id, wk.owner, if(ok, do: "ok", else: final || "expired"))

        if ok,
          do: mark(st, wk.owner, wk.items, "delivered"),
          else:
            (
              Logger.warning("watch wakes for #{wk.owner} expired undelivered")
              mark(st, wk.owner, wk.items, "expired")
            )
    end
  end

  # the owner is away: the queue parked the command until `owner_resumed`
  def cmd_held(st, id) do
    case st.wakes[id] do
      nil ->
        st

      wk ->
        command_row(st, "command.result", wk.owner, %{
          "cmd_id" => id,
          "state" => "held",
          "reason" => "owner away",
          "node" => wk.owner,
          "result" => %{"status" => "held"}
        })

        mark(st, wk.owner, wk.items, "held")
    end
  end

  defp result_row(st, id, owner, status) do
    command_row(st, "command.result", owner, Shadow.result(%{"id" => id, "status" => status, "node" => owner}))
  end

  # per-owner wake batch: capped, and flushed at most batch_ms * @max_batch_age after its first item
  def buffer(st, owner, new) do
    t = now(st)
    b = Map.get(st.wake_buf, owner, %{items: [], tref: nil, first: t})
    items = Wake.merge(b.items, new, &Restore.key/1)
    old? = Wake.old?(b.first, t, st.cfg.batch_ms)

    tref =
      if b.tref && old? do
        b.tref
      else
        if b.tref, do: Process.cancel_timer(b.tref)
        Process.send_after(self(), {:flush, owner}, Wake.flush_delay(items, st.cfg.batch_ms))
      end

    put_in(st.wake_buf[owner], %{b | items: items, tref: tref})
  end
end
