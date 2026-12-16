defmodule Polianka.Session.Server.Msg do
  @moduledoc "Message shaping helpers for a session: images, reminders, display text and inflight bookkeeping."

  require Logger
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Metrics
  alias Polianka.Session.Server.{Fanout}

  # J65: images ride along as jcode's [mime, base64] pairs
  def with_images(req, %{"images" => [_ | _] = imgs}), do: Map.put(req, :images, Enum.map(imgs, &image_pair/1))

  def with_images(req, _), do: req

  # jcode send_message system_reminder: hub context for the model that is not part of the user's text
  @doc false
  def with_reminder(req, %{"reminder" => r}) when is_binary(r) and r != "", do: Map.put(req, :system_reminder, r)

  def with_reminder(req, _), do: req

  # typed notice for the host UI: additive next to the legacy `[polianka]` text (old jcode still sniffs the text)
  @doc false
  def with_display(%{content: c} = req) when is_binary(c) do
    case Polianka.Notice.display(c) do
      nil -> req
      d -> Map.put(req, :display, d)
    end
  end

  def with_display(req), do: req

  def image_pair([m, b]), do: [m, b]
  def image_pair(%{"mime" => m, "data" => b}), do: [m, b]
  def image_pair(%{"mimeType" => m, "data" => b}), do: [m, b]

  @doc false
  def put_images(msg, nil), do: msg

  def put_images(msg, []), do: msg

  def put_images(msg, imgs) when is_list(imgs),
    do: Map.put(if(is_map(msg), do: msg, else: %{"text" => msg}), "images", imgs)

  @doc false
  # what Lili attached (sha256, name, bytes, mime) rides on the message to its durable user row
  def put_attachments(msg, atts) when is_list(atts) and atts != [] do
    case for(a <- Enum.take(atts, 20), att = attachment(a), do: att) do
      [] -> msg
      l -> Map.put(if(is_map(msg), do: msg, else: %{"text" => msg}), "attachments", l)
    end
  end

  def put_attachments(msg, _), do: msg

  defp attachment(%{"sha256" => sha} = a) when is_binary(sha) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, sha) do
      %{
        "sha256" => sha,
        "name" => String.slice(to_string(a["name"] || ""), 0, 200),
        "bytes" => if(is_integer(a["bytes"]), do: a["bytes"]),
        "mime" => String.slice(to_string(a["mime"] || ""), 0, 100)
      }
    end
  end

  defp attachment(_), do: nil

  def msg_text(%{"text" => t}), do: t
  def msg_text(t), do: t

  # What the agent receives: the human's messages carry an explicit "[<name> · <time>]" header on every
  # path (send, steer, queued, re-sent after restart); the durable transcript keeps msg_text. Hub and
  # session text names the human as configured (Polianka.Human).
  def wire_text(%{"actor" => a} = m) when a in ["human", "lili"], do: lili_mark(msg_text(m), m["at"])

  def wire_text(m), do: Polianka.Human.sub(msg_text(m))

  @doc "Prefix `text` with the human's header (idempotent: any `[<name> · <time>Z]` header counts)."
  def lili_mark(text, at \\ nil) do
    if Polianka.Human.header?(text), do: text, else: lili_header(at) <> "\n" <> text
  end

  @doc "`[Lili · 2026-11-23 21:49Z]`: the marker the agent sees on every message the human sends (name from Polianka.Human)."
  def lili_header(at \\ nil) do
    t =
      case at && DateTime.from_iso8601(at) do
        {:ok, dt, _} -> dt
        _ -> DateTime.utc_now()
      end

    "[" <> Polianka.Human.header_name() <> " · " <> Calendar.strftime(t, "%Y-%m-%d %H:%MZ") <> "]"
  end

  def stamp_human(%{"actor" => a} = m) when a in ["human", "lili"],
    do: Map.put_new(m, "at", DateTime.utc_now() |> DateTime.to_iso8601())

  def stamp_human(m), do: m

  # D1/F3: only what a person (or a session) wrote is worth sending again after a crash: system
  # lines (background-task notes, resume and relaunch notes, the continue nudge) are rebuilt by the
  # session itself when needed, and replaying them is what flooded sessions with old notices
  def inflight_add(d, msgs) do
    list = Map.get(d, :inflight, []) ++ Enum.filter(msgs, &replayable?/1)
    kept = cap_inflight(list)
    d |> Map.put(:inflight, kept) |> expire_old(inflight_overflow(list, kept))
  end

  # Unacked inputs that never settle (v2 settles by cmd_id only) must not pile up: a reconnect resends
  # the whole list at once (6.5k manager digests timed the socket out). Same text once (two inputs that carry their
  # own cmd_id are distinct sends and both stay: a person who sent "yes" twice meant two); of hub notices
  # (`[polianka] ...`, superseded by the next digest) only the newest @notices_max; newest @inflight_max overall.
  # What falls past @inflight_max is shown as expired by inflight_add/2, not dropped silently.
  @inflight_max 50
  @notices_max 3
  @doc false
  def cap_inflight(list) do
    newest = list |> Enum.reverse() |> Enum.uniq_by(&inflight_key/1)
    notices = newest |> Enum.filter(&hub_notice?(msg_text(&1))) |> Enum.drop(@notices_max) |> MapSet.new(&msg_text/1)

    newest
    |> Enum.reject(&MapSet.member?(notices, msg_text(&1)))
    |> Enum.take(@inflight_max)
    |> Enum.reverse()
  end

  defp inflight_key(%{"cmd_id" => id} = m) when is_binary(id), do: {msg_text(m), id}
  defp inflight_key(m), do: {msg_text(m), nil}

  # the inputs the cap pushes out of the resend list (the oldest unacked past @inflight_max). A same-text repeat
  # that stays in the list and a superseded hub notice are not overflow: they are the same send or replaced.
  @doc false
  def inflight_overflow(list, kept) do
    keep = MapSet.new(kept, &inflight_key/1)
    Enum.reject(list, &(MapSet.member?(keep, inflight_key(&1)) or hub_notice?(msg_text(&1))))
  end

  @doc false
  def replayable?(%{"actor" => "system"}), do: false

  def replayable?(%{"resume" => true}), do: false
  def replayable?(_), do: true

  # v2 settles an input only by its client_msg_id (Acks.settle). One sent without an id is never acked, so it
  # stays unacked and every relaunch re-queues it as a new turn. A plain text (sent with no options arrives as a
  # bare binary) becomes a map with a fresh id before it is persisted as in flight; an input with an id keeps it.
  def ensure_cmd_id(d, msg) do
    cond do
      not Acks.v2?(d) -> msg
      is_binary(msg) -> ensure_cmd_id(d, %{"text" => msg})
      is_map(msg) and replayable?(msg) and not has_cmd_id?(msg) -> Map.put(msg, "cmd_id", new_cmd_id())
      true -> msg
    end
  end

  defp cmd_id_of(%{"cmd_id" => c}), do: c
  defp cmd_id_of(_), do: nil

  defp has_cmd_id?(%{"cmd_id" => c}) when is_binary(c) and c != "", do: true
  defp has_cmd_id?(_), do: false

  @doc false
  def accepted?(%{"accepted" => _}), do: true
  def accepted?(_), do: false

  defp new_cmd_id, do: "hub-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp hub_notice?(t) when is_binary(t), do: Regex.match?(~r/\A\s*\[polianka[^\]\n]*\]/u, t)
  defp hub_notice?(_), do: false

  # D1/F2: a message jcode acknowledged is delivered: it leaves the recovery list now, not at turn end
  def inflight_ack(d, _msg) when :erlang.map_get(:harness_branch, d) == :v2, do: d

  def inflight_ack(d, msg) do
    inflight = Map.get(d, :inflight, [])

    case Enum.find_index(inflight, &(&1 == msg)) do
      nil -> d
      i -> Map.put(d, :inflight, List.delete_at(inflight, i))
    end
  end

  # A steer that left the steer list without going out (cleared by a bare cancel) is no longer in flight either:
  # recovery would send a message nobody wants any more (compared by command id when it has one, else by value)
  def inflight_drop(d, msgs) do
    gone = fn m -> Enum.any?(msgs, &same_input?(&1, m)) end
    Map.put(d, :inflight, Enum.reject(Map.get(d, :inflight, []), gone))
  end

  defp same_input?(a, b) do
    case {cmd_id_of(a), cmd_id_of(b)} do
      {c, c} when is_binary(c) -> true
      _ -> a == b
    end
  end

  def bump_seq(d), do: Map.put(d, :turn_seq, Map.get(d, :turn_seq, 0) + 1)

  # R8 / J5 B4: inputs in flight at a restart. A daemon with msg_ids dedupes the resend by its
  # client_msg_id; one without it gets them again (at least once beats losing her message).
  def recover_inputs(d, how \\ :launched, working \\ false, delivered \\ MapSet.new()),
    do: requeue_inputs(d, how, working, delivered)

  # v2 settles an input only by its id, so one without an id cannot be told apart from an input jcode already got
  # (the turn end drops such entries too): a recovery on the v2 branch does not send those again
  defp split_settleable(d, inflight) do
    if Acks.v2?(d), do: Enum.split_with(inflight, &has_cmd_id?/1), else: {inflight, []}
  end

  defp split_owned(d, all, how) do
    if how != :launched and Acks.v2?(d), do: Enum.split_with(all, &accepted?/1), else: {[], all}
  end

  # An input the daemon accepted long ago and never injected is not coming: a daemon that held it for this long ran
  # it or lost it with its session, and sending it again would deliver a day-old message as news. After a relaunch
  # only inputs accepted within `@accepted_ttl_ms` go out again (under a fresh id); entries marked before the
  # timestamp existed have none and count as old. A session that was in a turn when the daemon went away (`working`)
  # has no old inputs: a follow-up the daemon queued during a long turn is still waiting for it, and only the resend
  # delivers it. Returns `{fresh, old}`; `expire_old/2` then shows each old input as expired, so the user can resend it.
  @accepted_ttl_ms 600_000
  defp split_old(d, inflight, how, working) do
    now = System.system_time(:millisecond)

    old? = fn m ->
      accepted?(m) and (not is_integer(m["accepted_at"]) or now - m["accepted_at"] > @accepted_ttl_ms)
    end

    if how == :launched and not working and Acks.v2?(d),
      do: Enum.split_with(inflight, &(not old?.(&1))),
      else: {inflight, []}
  end

  defp log_skipped(d, owned, unsettled, old) do
    if old != [] do
      ids = Enum.map(old, & &1["cmd_id"])

      Logger.warning(
        "session #{d.id}: #{length(old)} inputs the daemon accepted long ago marked expired, not sent again: #{inspect(ids)}"
      )
    end

    if owned != [] do
      ids = Enum.map(owned, & &1["cmd_id"])
      Logger.info("session #{d.id}: #{length(owned)} inputs the daemon already holds not sent again: #{inspect(ids)}")
    end

    if unsettled != [] do
      sample = Enum.map(unsettled, &(&1 |> msg_text() |> to_string() |> String.slice(0, 60)))

      Logger.warning(
        "session #{d.id}: #{length(unsettled)} inputs without a command id not sent again: #{inspect(sample)}"
      )
    end
  end

  # an accepted input too old to send again is shown as expired (its bubble offers Resend), not dropped silently;
  # the input itself is not sent
  defp expire_old(d, old) do
    Enum.reduce(old, d, fn
      %{"cmd_id" => c}, acc when is_binary(c) and c != "" -> Fanout.publish(acc, Acks.expired(acc, c))
      _m, acc -> acc
    end)
  end

  # an input the daemon accepted (`"accepted"` set by Acks.settle) is the daemon's: a reattach to the same daemon
  # (`how` is not `:launched`) leaves it in the list, in case of a `session_closed` discard, and does not send it again.
  # E1: `delivered` holds the command ids the old daemon injected into a turn (read from the event store by the connect
  # task, `Connect.delivered_cmds/1`): a relaunched daemon remembers none of them, so they are not sent again.
  def requeue_inputs(d, how \\ :launched, working \\ false, delivered \\ MapSet.new()) do
    {owned, rest_inflight} = split_owned(d, Map.get(d, :inflight, []), how)
    {fresh, old} = split_old(d, rest_inflight, how, working)
    {fresh, injected} = split_injected(fresh, how, delivered)
    {inflight, unsettled} = split_settleable(d, fresh)
    log_skipped(d, owned, unsettled, old)
    d = expire_old(d, old)
    log_injected(d, injected)

    # the old daemon records an id as seen when it acks the message, before the accepted frame reaches us, so a
    # daemon that died in between holds ids we never marked: under the same id the new daemon answers "duplicate"
    # and drops the input. So after a relaunch an input we never saw accepted goes out under a fresh wire id (an id
    # the daemon never saw costs nothing). An input we saw accepted keeps its wire id: a daemon that still remembers
    # it answers "duplicate" (it holds the input), one that does not accepts it once. A reattach keeps every id.
    marked =
      Enum.map(inflight, fn
        m when is_map(m) -> m |> fresh_wire_id(d, how) |> Map.put("recovered", true)
        t -> %{"text" => t, "recovered" => true}
      end)

    # a resume note queued at connect stays first
    {lead, rest} = Enum.split_while(:queue.to_list(d.follow_ups), &(is_map(&1) and &1["resume"] == true))
    d = %{d | follow_ups: :queue.from_list(lead ++ marked ++ rest)} |> Map.put(:inflight, owned)

    announce_recovered(d, inflight, how)
  end

  # E1: an input the old daemon injected into a turn is done. Only a relaunch reads the event store (a reattach keeps
  # its inputs with the daemon that holds them). Returns `{rest, injected}`.
  defp split_injected(fresh, :launched, delivered) do
    if MapSet.size(delivered) == 0,
      do: {fresh, []},
      else: Enum.split_with(fresh, &(not injected?(&1, delivered)))
  end

  defp split_injected(fresh, _how, _delivered), do: {fresh, []}

  defp injected?(m, delivered), do: is_map(m) and MapSet.member?(delivered, m["cmd_id"])

  defp log_injected(_d, []), do: :ok

  defp log_injected(d, injected) do
    ids = Enum.map(injected, & &1["cmd_id"])

    Logger.info(
      "session #{d.id}: #{length(injected)} inputs the daemon already injected not sent again: #{inspect(ids)}"
    )
  end

  defp fresh_wire_id(m, d, :launched), do: if(accepted?(m), do: Acks.redeliver(d, m), else: Acks.resend(d, m))
  defp fresh_wire_id(m, d, _how), do: if(accepted?(m), do: Acks.resend(d, m), else: m)

  defp announce_recovered(d, [], _how), do: d

  defp announce_recovered(d, inflight, how) do
    Metrics.event(d.id, :inputs_recovered, %{resent: length(inflight), delivered: 0})
    sample = Enum.map(inflight, &(&1 |> msg_text() |> to_string() |> String.slice(0, 60)))

    Logger.warning(
      "session #{d.id}: #{length(inflight)} unacknowledged inputs sent again (#{how}): #{inspect(sample)} " <>
        "ids=#{inspect(Enum.map(inflight, &cmd_id_of/1))}"
    )

    Fanout.fanout(d, %{
      "ev" => "inputs_recovered",
      "resent" => length(inflight),
      "delivered" => 0,
      "how" => "unacked",
      "reason" => "not acknowledged",
      "texts" => sample
    })
  end

  # Durable record of the prompt (message_accepted carries no content); id is deterministic
  # per turn and text so a re-emit after restart dedups in core.
  def user_event(d, msg) do
    text = Polianka.ContextRef.strip(msg_text(msg))

    # H10: the command id keeps two identical texts sent in one turn as separate rows (a re-emit of the same command still dedups)
    cid = if is_map(msg) and is_binary(msg["cmd_id"]), do: msg["cmd_id"], else: ""

    h =
      :crypto.hash(:sha256, [d.jsid || "", to_string(d.turns), text, 0, cid])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    ev = %{"ev" => "user", "id" => "#{d.jsid}:user:#{h}", "session_id" => d.jsid, "text" => text}
    d = Map.put(d, :own_sent, Polianka.Tools.HumanInput.note_send(Map.get(d, :own_sent, []), text))
    actor = if is_map(msg), do: msg["actor"]
    # A turn Lili started stays hers: notices and steers injected later don't take it over.
    turn_actor = if actor == "human" or Map.get(d, :turn_actor) == "human", do: "human", else: actor || "agent"
    d = d |> Map.put(:turn_actor, turn_actor) |> bump_seq()

    d =
      if actor == "human",
        do: Map.put(d, :last_human, %{"text" => text, "at" => System.system_time(:millisecond)}),
        else: d

    ev = if actor, do: Map.put(ev, "actor", actor), else: ev
    Fanout.fanout(d, if(is_map(msg), do: from_msg(ev, msg), else: ev))
  end

  # via, attachments and the command id ride from the message onto the durable row
  defp from_msg(ev, msg) do
    ev = if is_binary(msg["via"]), do: Map.put(ev, "via", msg["via"]), else: ev
    ev = if is_list(msg["attachments"]), do: Map.put(ev, "attachments", msg["attachments"]), else: ev
    if msg["cmd_id"], do: Map.put(ev, "cmd_id", msg["cmd_id"]), else: ev
  end
end
