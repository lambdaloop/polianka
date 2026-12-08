defmodule Polianka.Records.Settings.Reconciler do
  @moduledoc """
  Owner (`"node:<topic>"`) of `session_settings` and `topic_settings` (lane B, spec issue row 6).

  `session_settings`: the pass reads the session row in the topic edge (`Polianka.Records.Settings.in_edge/2`).

    * Access, settings, autonomy: wanted keys the row does not hold are written to the row.
    * Model and thinking, session connected (a connect held in `Polianka.Records.Settings.live/1`, or a live row):
      the wanted values are sent where the harness runs something else and read back
      (`Polianka.Edge.Runtime.Models.apply_want/4`); the row takes what the harness runs. Seen is `"ok"` with the
      epoch of the connect only when the read-back is the wanted model and effort; else seen `"error"` with what the
      harness runs (the hold stays, the hold timer queues the key again).
    * Not connected: the row takes the wanted values (the next start sends them); seen `"ok"` says so, without an
      epoch, so the next connect still applies them before its first turn.

  A connect hold is released only by a seen `"ok"` naming the wanted version and that connect's epoch. A turn
  therefore runs only on a confirmed model and effort (quint `VERSIONED_SEEN`, property `NoWrongModelTurn`).

  `topic_settings`: wanted keys the topic's settings do not hold are written (`watches_paused` included); seen is
  what the topic then holds.
  """

  use Polianka.Records.Reconciler
  require Logger

  alias Polianka.Edge.Runtime.{Mirror, Models, Ops, SettingsCache}
  alias Polianka.Records.{Reconciler, Settings, Store}

  @row_keys ~w(access settings autonomy)

  @impl true
  def fetch({"session_settings", sid}, _state), do: {:ok, %{live: Settings.live(sid)}}
  def fetch({_kind, _id}, _state), do: {:ok, %{live: nil}}

  @impl true
  def reconcile(%{wanted: nil}, _actual, _state), do: :unchanged
  def reconcile(%{wanted: %{state: "ending"}}, _actual, _state), do: {:seen, "gone", "ended", %{}}

  def reconcile(%{wanted: w} = pair, {:ok, %{live: live}}, _state) do
    cond do
      w.kind == "session_settings" -> session(pair, live)
      w.kind == "topic_settings" -> topic(pair)
      true -> :unchanged
    end
  end

  def reconcile(_pair, {:error, why}, _state), do: {:error, why}

  # ---- session_settings ---------------------------------------------------------------------------------------

  defp session(%{wanted: w} = pair, live) do
    case snapshot(w.topic, w.id) do
      {:ok, {nil, _m, _st}} -> {:pending, "no session row on this node", %{}}
      {:ok, {row, m, st}} -> session_row(pair, row, m, st, live)
      {:error, why} -> {:pending, "topic edge: #{inspect(why, limit: 5)}", %{}}
    end
  end

  defp session_row(%{wanted: w, seen: s} = pair, row, m, st, live) do
    sid = w.id
    data = w.data || %{}
    fix_row(w.topic, sid, Map.take(data, @row_keys), row)
    want = Map.take(data, ~w(model thinking))
    connected? = live != nil or row["status"] == "live"
    epoch = epoch(live, connected?, s)

    cond do
      want == %{} -> rows_seen(w, sid, epoch)
      Store.caught_up?(pair) and ok?(s) and seen_epoch(s) == epoch -> :unchanged
      connected? -> apply_live(w, st, m, sid, want, epoch || "live")
      true -> store_for_start(w, sid, want)
    end
  end

  # this connect's epoch: the held connect's, else (running, no hold) the one the last seen named
  defp epoch(%{epoch: e}, _connected?, _seen), do: e
  defp epoch(nil, true, seen), do: seen_epoch(seen)
  defp epoch(nil, false, _seen), do: nil

  defp snapshot(topic, sid),
    do: Settings.in_edge(topic, fn st -> {{Mirror.row(st, sid), Ops.mod(st), st}, st} end)

  defp fix_row(_topic, _sid, want, _row) when want == %{}, do: :ok

  defp fix_row(topic, sid, want, row) do
    diff = for {k, v} <- want, row[k] != v, into: %{}, do: {k, v}
    if diff != %{}, do: Settings.in_edge(topic, fn st -> {:ok, Ops.update(st, sid, diff)} end)
    :ok
  end

  # the harness: send what differs, read back, the row takes what the harness runs
  defp apply_live(w, st, m, sid, want, epoch) do
    {have, fails} = Models.apply_want(st, m, sid, want)
    picked = Map.take(w.data || %{}, ["picked_at"])
    row_now = write_row(w.topic, sid, Map.merge(Map.take(have, ~w(model thinking)), picked))
    seen = Map.merge(observed(row_now, w.data), Map.put(have, "epoch", epoch))

    if matches?(want, have) do
      {:ok, "applied to the harness", seen}
    else
      {:seen, "error", "harness runs #{inspect(have)}#{fail_text(fails)}", seen}
    end
  end

  defp fail_text([]), do: ""
  defp fail_text(fails), do: "; " <> Enum.join(fails, "; ")

  # not running: the row takes the pick, the next start sends it (Models.restore_model reads the row)
  defp store_for_start(w, sid, want) do
    row_now = write_row(w.topic, sid, Map.merge(want, Map.take(w.data || %{}, ["picked_at"])))
    seen = Map.put(observed(row_now, w.data), "applies", "next_start")

    if matches?(want, row_now || %{}),
      do: {:ok, "stored for the next start", seen},
      else: {:seen, "error", "row not written", seen}
  end

  defp rows_seen(w, sid, epoch) do
    case Settings.in_edge(w.topic, fn st -> {Mirror.row(st, sid), st} end) do
      {:ok, %{} = row} ->
        seen = observed(row, w.data) |> put_epoch(epoch)

        if Enum.all?(Map.take(w.data || %{}, @row_keys), fn {k, v} -> row[k] == v end),
          do: {:ok, "row holds it", seen},
          else: {:seen, "error", "row differs", seen}

      other ->
        {:pending, "topic edge: #{inspect(other, limit: 5)}", %{}}
    end
  end

  defp put_epoch(m, nil), do: m
  defp put_epoch(m, e), do: Map.put(m, "epoch", e)

  defp write_row(topic, sid, attrs) do
    res =
      Settings.in_edge(topic, fn st ->
        st = Ops.update(st, sid, attrs)

        case Mirror.row(st, sid) do
          %{} = s ->
            Polianka.Edge.Runtime.publish(st, s, "session.status", Map.take(attrs, ~w(model thinking)))
            {s, st}

          nil ->
            {nil, st}
        end
      end)

    case res do
      {:ok, row} -> row
      _ -> nil
    end
  end

  defp observed(nil, _data), do: %{}
  defp observed(row, data), do: Map.take(row, Map.keys(data || %{}) -- ["picked_at"])

  defp matches?(want, have) do
    (want["model"] == nil or Models.same_model(want["model"], have["model"])) and
      (want["thinking"] == nil or want["thinking"] == have["thinking"])
  end

  defp ok?(%{state: "ok"}), do: true
  defp ok?(_), do: false

  defp seen_epoch(%{data: %{"epoch" => e}}), do: e
  defp seen_epoch(_), do: nil

  # ---- topic_settings -----------------------------------------------------------------------------------------

  defp topic(%{wanted: w}) do
    case apply_topic(w) do
      {:ok, now} ->
        seen = Map.take(now, Map.keys(w.data || %{}))

        if seen == w.data,
          do: {:ok, "topic holds it", seen},
          else: {:seen, "error", "topic differs", seen}

      other ->
        {:pending, "topic edge: #{inspect(other, limit: 5)}", %{}}
    end
  end

  # writes the wanted keys the topic does not hold; {:ok, the topic's settings plus its autonomy}
  defp apply_topic(w) do
    want = Map.take(w.data || %{}, Settings.topic_keys())
    t = w.id

    Settings.in_edge(w.topic, fn st ->
      all = Map.get(st, :topic_settings, %{})
      cur = all[t] || %{}
      diff = for {k, v} <- want, cur[k] != v, into: %{}, do: {k, v}

      st =
        if diff == %{} do
          st
        else
          all = Map.put(all, t, Map.merge(cur, diff))
          pause_hub(t, diff)
          st |> Map.put(:topic_settings, all) |> SettingsCache.put(t, all, diff)
        end

      auto = get_in(Map.get(st, :autonomy) || %{}, ["topics", t])
      {Map.put(Map.get(st.topic_settings, t, %{}), "autonomy", auto), st}
    end)
  end

  # lane J: a changed watches_paused pauses or resumes the topic's watch hub (an archive pause, the old path's
  # topic_watches reason). A cast only; a topic with no hub running has no armed watch to pause.
  defp pause_hub(t, %{"watches_paused" => on?}) when is_boolean(on?) do
    if hub = Polianka.Edge.Runtime.Hosts.watches(t), do: Polianka.Watches.topic_pause(hub, on?, "topic_archived")
    Logger.info("records settings: topic #{t} watches_paused=#{on?} applied to the watch hub")
  end

  defp pause_hub(_t, _diff), do: :ok

  # ---- results ------------------------------------------------------------------------------------------------

  # The hold of a connect is released only once seen names the wanted version for that connect's epoch. A connect
  # queued after this pass read is kept.
  @impl true
  def finish(%{wanted: w} = pair, result, ctx) do
    res = Reconciler.write_result(pair, result, ctx)

    with %{kind: "session_settings", id: sid} <- w do
      ungate(ctx, w, result)
      live = Settings.live(sid)

      cond do
        live && served?(pair, result, live, res) -> Settings.done(sid, live)
        live || Settings.gated?(sid) -> retry_held(w, result)
        true -> :ok
      end
    end

    res
  end

  def finish(item, result, ctx), do: Reconciler.write_result(item, result, ctx)

  # a held connect whose apply failed (harness refused, error seen at this version): try again soon, the session is
  # waiting on it. Nothing else would rerun a caught-up record before the next sweep or hold timer.
  defp retry_held(%{kind: k, id: id}, {:seen, "error", _, _}) do
    Process.send_after(Settings.runner(), {:enqueue, {k, id}}, Settings.conf(:held_retry_ms, 1_000))
    :ok
  end

  defp retry_held(_w, {:pending, _, _}), do: :ok

  # the pass read an older connect (or none): a connect that came while it ran had its enqueue dropped by the runner
  # (one pass per key, runner.ex enqueue), so queue it again just after this pass ends
  defp retry_held(%{kind: k, id: id}, _result) do
    Process.send_after(Settings.runner(), {:enqueue, {k, id}}, Settings.conf(:held_requeue_ms, 50))
    :ok
  end

  # a pick's delivery gate lifts once seen names its version ok (an ended record lifts it too)
  defp ungate(_ctx, %{id: sid}, {:seen, "gone", _, _}), do: Settings.ungate(sid, :all)

  defp ungate(ctx, %{kind: k, id: sid}, _result) do
    case Store.get(ctx.store, k, sid, "seen") do
      %{state: "ok", seen_version: v} when is_integer(v) -> Settings.ungate(sid, v)
      _ -> :ok
    end
  end

  defp served?(_pair, {:ok, _, %{"epoch" => e}}, %{epoch: e}, {:ok, _}), do: true
  defp served?(%{seen: %{state: "ok", data: %{"epoch" => e}}}, :unchanged, %{epoch: e}, {:ok, _}), do: true
  defp served?(_pair, _result, _live, _res), do: false
end
