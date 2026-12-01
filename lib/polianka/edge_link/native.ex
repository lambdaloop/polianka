defmodule Polianka.EdgeLink.Native do
  @moduledoc """
  Transcript projection for sessions hosted by the Elixir edge (`Polianka.Session.Server`).

  The edge publishes jcode harness events over the link in EventStore shape
  (`%{"type", "id", "payload"}`, payload = the jcode event without `"ev"`). `entries/1` is pure:
  it turns one durable event into `transcript_entry` bodies in the shape `Polianka.Topic.Transcript`
  stores (`entry_id`, `kind`, `role`, `text`, `tool`, `ts`). Entry ids derive from the event id
  (or the tool call id), so replays and re-emits are idempotent.

    * `user` -> kind `user`
    * `text_done` -> kind `assistant_text` (full text; deltas are live only)
    * `tool_start` -> kind `tool_call` (name only; `tool_done` later fills in the input)
    * `tool_done` -> kind `tool_call` (name + input) and kind `tool_result` (output / error)

    * `turn_failed` -> kind `error` (role system: the failure, its class and any scheduled auto-resume)

  Everything else (message_accepted, turn_done, ...) yields no entry.

  `protocol_events/1` turns a turn end (`turn_done` / `turn_stopped` / `turn_failed`) into the
  protocol events the TS host emits at settle (root.ts settle): `turn.ended` (outcome, duration,
  tools_used, cost_delta_usd), `turn.error` for an errored turn, and a cost-only `session.status`
  when the turn carries cumulative cost. The edge attaches the turn summary (`Native.Turn.finish/3`)
  under payload `"turn"`; without it the turn state still reaches the hub, with null cost.

  `project/4` writes the entries and broadcasts live frames; `relay_delta/3` relays a coalesced
  live text delta on `"node:" <> sid` as `{:stream, sid, %{"ev" => "text_delta", "text" => t}}`.
  """
  require Logger

  alias Polianka.Topic.Transcript
  alias Polianka.EdgeLink.Native.{ToolArgs, Turn}
  import Polianka.EdgeLink.Native.ToolArgs, only: [cap: 2]

  @doc "Transcript entry bodies for one link event (pure)."
  def entries(%{"type" => type} = ev) do
    p = if is_map(ev["payload"]), do: ev["payload"], else: %{}
    entries(type, p, ev["id"] || p["id"], ts(ev, p))
  end

  def entries(_), do: []

  defp entries("user", p, id, ts) when is_binary(id), do: user_entry(p, id, ts)
  defp entries("text_done", p, id, ts) when is_binary(id), do: text_done_entry(p, id, ts)

  defp entries("tool_start", %{"call_id" => c} = p, _id, ts) when is_binary(c) and c != "",
    do: tool_start_entry(p, c, ts)

  defp entries("tool_exec", %{"call_id" => c, "input" => i} = p, _id, ts) when is_binary(c) and c != "" and i != nil,
    do: tool_exec_entry(p, c, ts)

  defp entries("tool_done", %{"call_id" => c} = p, _id, ts) when is_binary(c) and c != "",
    do: tool_done_entries(p, c, ts)

  defp entries("turn_failed", p, id, ts) when is_binary(id), do: turn_failed_entry(p, id, ts)
  defp entries("thinking", p, id, ts) when is_binary(id), do: thinking_entry(p, id, ts)
  defp entries("model_change", %{"silent" => true}, _id, _ts), do: []
  defp entries("model_change", p, id, ts) when is_binary(id), do: model_change_entry(p, id, ts)
  defp entries("compaction", p, id, ts) when is_binary(id), do: compaction_entry(p, id, ts)
  defp entries("custom", %{"id" => mid} = p, _id, ts) when is_binary(mid), do: custom_entry(p, mid, ts)
  defp entries(_, _, _, _), do: []

  # provenance: only an actor of human/lili makes this Lili's bubble; "src" marks a native row so a
  # missing actor means "not proven human" rather than "legacy, guess from the text"
  defp user_entry(p, id, ts) do
    e =
      entry("u:" <> id, "user", "user", ts, %{"text" => text(p["text"]), "src" => "native"})
      |> maybe("actor", p["actor"])
      |> maybe("via", p["via"])

    [if(p["cmd_id"], do: Map.put(e, "cmd_id", p["cmd_id"]), else: e)]
  end

  defp text_done_entry(p, id, ts) do
    case text(p["text"]) do
      "" ->
        []

      t ->
        [
          entry(
            "a:" <> id,
            "assistant_text",
            "assistant",
            ts,
            %{"text" => t}
            |> maybe("message_id", p["message_id"])
            |> maybe("usage", (is_map(p["usage"]) && p["usage"]) || nil)
          )
        ]
    end
  end

  # jcode's tool_start carries only call_id and name today; if it ever carries `input`, the running
  # row shows its intent and a <= 2 KB args summary until tool_done fills in the full args
  defp tool_start_entry(p, c, ts),
    do: [entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => start_tool(p, c)})]

  # tool_exec: the assembled input is known, same row id as tool_start/tool_done; no input (old
  # daemon) -> no entry, so the running row is never downgraded
  defp tool_exec_entry(p, c, ts),
    do: [entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => start_tool(p, c)})]

  defp tool_done_entries(p, c, ts) do
    call = %{"name" => p["name"], "call_id" => c} |> Map.merge(tool_args(p["name"], p["input"]))
    out = text(p["output"])
    out = if byte_size(out) > 8000, do: cap(out, 8000), else: out

    res =
      maybe(%{"name" => p["name"], "call_id" => c, "output" => out}, "error", p["error"]) |> maybe("diff", edit_diff(p))

    [
      entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => call}),
      entry("tr:" <> c, "tool_result", "tool", ts, %{
        "text" => if(p["error"], do: text(p["error"]), else: out),
        "tool" => res
      })
    ]
  end

  # a failed turn is visible in the transcript (TS: the turn.error card); one row per turn end
  defp turn_failed_entry(p, id, ts) do
    t = if is_map(p["turn"]), do: p["turn"], else: %{}
    err = if Turn.generic?(t["error"]), do: Turn.reason_text(p, "turn_failed"), else: text(t["error"])
    info = classify_error(err)
    plan = if is_map(t["auto_resume"]), do: t["auto_resume"], else: %{}
    tail = if plan["in_s"], do: " · auto-retry in #{Polianka.Wake.AutoResume.in_text(plan["in_s"])}", else: ""

    [
      entry("err:" <> id, "error", "system", ts, %{
        "text" => "Turn failed (#{info.label}): #{err}#{tail}",
        "error" => %{
          "message" => err,
          "error_class" => info.cls,
          "retryable" => info.retryable,
          "auto_resume" => plan["in_s"] && plan
        }
      })
    ]
  end

  # J16: the assistant's reasoning of one step (closed at its text / tool / turn end)
  defp thinking_entry(p, id, ts) do
    case text(p["text"]) do
      "" -> []
      t -> [entry("th:" <> id, "thinking", "assistant", ts, %{"text" => t})]
    end
  end

  # J13/J14: the transcript divider of a model / thinking switch
  defp model_change_entry(p, id, ts),
    do: [entry("mc:" <> id, "model_change", "system", ts, %{"text" => text(p["text"])})]

  # J20: a context compaction row
  defp compaction_entry(p, id, ts),
    do: [entry("cp:" <> id, "compaction", nil, ts, %{"text" => text(p["text"] || "compacted")})]

  # J29: a root-injected custom message (entry c_<msg_id>, as TS jcode-map custom)
  defp custom_entry(p, mid, ts),
    do: [
      entry(
        "c_" <> mid,
        "custom",
        nil,
        ts,
        %{"text" => text(p["text"]), "custom_type" => p["custom_type"]} |> maybe("ref", p["ref"])
      )
    ]

  # B88 (TS transcript.ts toolCallInfo/capArgs): write/edit args keep 256 kB, other tools 16 kB per
  # string and 50 array items; `args_cut` maps the dotted path of each cut value to its line / item count
  @doc false
  defp start_tool(p, c) do
    t = %{"name" => p["name"], "call_id" => c}

    case p["input"] do
      %{} = input0 ->
        input = Polianka.ContextRef.strip_deep(input0)

        t =
          maybe(
            t,
            "intent",
            (is_binary(input["intent"]) &&
               if(byte_size(input["intent"]) > 500, do: cap(input["intent"], 500), else: input["intent"])) || nil
          )

        json = JSON.encode!(input)
        if byte_size(json) <= 2048, do: Map.put(t, "args", input), else: Map.put(t, "args_summary", cap(json, 2048))

      s when is_binary(s) and s != "" ->
        Map.put(t, "args_summary", if(byte_size(s) > 2048, do: cap(s, 2048), else: s))

      _ ->
        t
    end
  end

  defdelegate tool_args(name, args), to: ToolArgs

  # an edit's context diff (pi: details.diff), capped like write args
  defp edit_diff(p) do
    d = p["diff"] || (is_map(p["details"]) && p["details"]["diff"]) || nil

    if is_binary(d) and d != "",
      do: if(byte_size(d) > ToolArgs.write_str_max(), do: cap(d, ToolArgs.write_str_max()), else: d)
  end

  defp entry(id, kind, role, ts, extra),
    do: Map.merge(%{"entry_id" => id, "kind" => kind, "role" => role, "ts" => ts}, extra)

  defp maybe(m, _k, nil), do: m
  defp maybe(m, k, v), do: Map.put(m, k, v)

  defp text(t) when is_binary(t), do: t
  defp text(nil), do: ""
  defp text(t), do: inspect(t)

  defp ts(ev, p) do
    case ev["ts"] || p["ts"] do
      t when is_binary(t) -> t
      _ -> DateTime.utc_now() |> DateTime.to_iso8601()
    end
  end

  @doc """
  Write the transcript entries of `evs` (one topic, link order) for their session and broadcast
  `{:ext_stream, topic, %{"node" => sid, "ev" => %{"type" => "message_end"}}}` on
  `"stream:" <> topic` per session that got entries. The session id is `payload.sid`.
  """
  def project(store, store_name, topic, evs) do
    evs
    |> Enum.group_by(fn ev -> is_map(ev["payload"]) && ev["payload"]["sid"] end)
    |> Enum.each(fn
      {sid, list} when is_binary(sid) ->
        # each step is isolated: a failed transcript write must not drop the batch's protocol events
        # (turn.ended / session.reported, which have no other source) nor another session's entries
        isolated(topic, sid, :protocol, fn -> put_protocol(store, store_name, topic, list) end)
        isolated(topic, sid, :transcript, fn -> put_transcript(store, store_name, topic, sid, list) end)

        isolated(topic, sid, :compaction, fn -> refresh_compactions(topic, sid, list) end)

      _ ->
        :ok
    end)
  end

  defp put_transcript(store, store_name, topic, sid, list) do
    case Enum.flat_map(list, &entries/1) do
      [] ->
        :ok

      es ->
        # a tool_call entry from tool_start and tool_done of one batch: keep the last
        es = es |> Enum.reverse() |> Enum.uniq_by(& &1["entry_id"]) |> Enum.reverse()

        case retry_put(fn -> Transcript.put(store, store_name, topic, sid, es, nil) end) do
          :ok ->
            broadcast("stream:" <> topic, {:ext_stream, topic, %{"node" => sid, "ev" => %{"type" => "message_end"}}})

          {:error, e} ->
            # the live rows stay on screen but no stored row exists: count and log the loss
            Polianka.Counters.fallback(:transcript_dropped, {topic, sid, length(es), e})
            Logger.error("transcript of #{sid} in #{topic} dropped #{length(es)} entries: #{inspect(e)}")
        end
    end
  end

  @transcript_attempts 3
  @transcript_wait_ms 100

  @doc """
  Run a transcript write, retrying a returned failure (store read or write timeout) with a doubling
  wait. Exceptions and exits still reach `project/4`'s isolation. Returns `:ok` or the last `{:error, _}`.
  """
  def retry_put(put, attempts \\ @transcript_attempts, wait \\ @transcript_wait_ms) do
    case put.() do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      _failed when attempts > 1 ->
        Process.sleep(wait)
        retry_put(put, attempts - 1, wait * 2)

      {:error, _} = err ->
        err

      other ->
        {:error, other}
    end
  end

  defp put_protocol(store, store_name, topic, list) do
    case Enum.flat_map(list, &protocol_events/1) do
      [] -> :ok
      pes -> {:ok, _} = store.append(store_name, topic, enrich_reports(pes, topic, fn -> topic_projection(topic) end))
    end
  end

  defp refresh_compactions(topic, sid, list) do
    for %{"type" => "compaction"} = ev <- list,
        do: refresh_after_compaction(topic, sid, ev, fn -> topic_projection(topic) end)
  end

  defp isolated(topic, sid, step, fun) do
    fun.()
  rescue
    e -> Logger.warning("projection #{step} of #{sid} in #{topic} failed: #{Exception.message(e)}")
  catch
    :exit, e -> Logger.warning("projection #{step} of #{sid} in #{topic} failed: #{inspect(e)}")
  end

  @doc """
  C33: a settle report (`session.reported`, not interim `waiting`) becomes the full report as
  contact_parent would make it (`Tools.session_report`: report.json, snapshot, siblings), keeping
  the settle extras. `proj_fun` returns the core projection or nil (then the bare event stays).
  """
  def enrich_reports(pes, topic, proj_fun) do
    Enum.flat_map(pes, fn
      %{"type" => "session.reported", "payload" => %{"reason" => r} = pl} = ev when r != "waiting" ->
        with proj when proj != nil <- proj_fun.(),
             {:ok, [_ | _] = evs} <-
               Polianka.Tools.Hub.session_report(proj, topic, pl["session"], r, pl["takeaway"], ev["ts"], ev["id"]) do
          Enum.map(evs, fn
            %{"type" => "session.reported"} = e ->
              %{e | "payload" => Map.merge(Map.take(pl, ~w(waiting_for stopped_by at)), e["payload"])}

            e ->
              e
          end)
        else
          _ -> [ev]
        end

      ev ->
        [ev]
    end)
  rescue
    _ -> pes
  end

  @doc "TS children.ts compaction_end: deliver the ledger refresh with the report outline."
  def refresh_after_compaction(topic, sid, ev, proj_fun) do
    with proj when proj != nil <- proj_fun.() do
      Polianka.Tools.Hub.ledger_refresh(proj, topic, sid, ev["id"] || get_in(ev, ["payload", "id"]) || "c")
    end
  rescue
    _ -> :ok
  end

  # the topic's own projection (the report builders read its sessions / ledger rows), nil when unavailable
  defp topic_projection(topic) do
    case Polianka.Topic.projection_state(topic) do
      {:ok, proj} -> proj
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @doc "Relay a live (coalesced) text delta of session `sid` to its page."
  def relay_delta(sid, _topic, %{"type" => "text_delta", "payload" => %{"text" => t}})
      when is_binary(sid) and is_binary(t),
      do: broadcast("node:" <> sid, {:stream, sid, %{"ev" => "text_delta", "text" => t}})

  # a live tool event (I11): the raw session event, same shape as a same-node `{:stream, sid, ev}`
  def relay_delta(sid, _topic, %{"type" => k, "payload" => %{} = p})
      when is_binary(sid) and k in ~w(tool_start tool_exec tool_done),
      do: broadcast("node:" <> sid, {:stream, sid, Map.put(p, "ev", k)})

  def relay_delta(_, _, _), do: :ok

  @doc "Transcript page rows for a live tool event (an `ev` + `call_id` map), same ids as the durable entries."
  def live_entries(%{"ev" => k} = ev) when k in ~w(tool_start tool_exec tool_done) do
    p = Map.delete(ev, "ev")
    entries(k, p, nil, ts(%{}, p))
  end

  def live_entries(_), do: []

  @doc """
  Protocol events for one link event (pure): `turn.ended` (+ `turn.error`, + cost `session.status`)
  for a turn end of session `payload.sid`; `[]` for anything else. Ids derive from the link event id.
  """
  # a compaction's own end (Session.Server marks it) is not a turn
  def protocol_events(%{"payload" => %{"compaction" => true}}), do: []

  def protocol_events(%{"type" => type, "payload" => %{"sid" => sid} = p} = ev)
      when type in ~w(turn_done turn_stopped turn_failed) and is_binary(sid),
      do: pe_turn_end(type, sid, p, ev)

  def protocol_events(%{"type" => "launch_failed", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid),
    do: pe_launch_failed(sid, p, ev)

  def protocol_events(%{"type" => "context", "payload" => %{"sid" => sid, "tokens" => tok} = p} = ev)
      when is_binary(sid) and is_number(tok),
      do: pe_context(sid, tok, p, ev)

  def protocol_events(%{"type" => "queue_update", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid),
    do: pe_queue_update(sid, p, ev)

  def protocol_events(%{"type" => type, "payload" => %{"sid" => sid} = p} = ev)
      when type in ~w(model_change applied) and is_binary(sid),
      do: pe_model(sid, p, ev)

  def protocol_events(%{"type" => "status", "payload" => %{"sid" => sid, "status" => s} = p} = ev)
      when is_binary(sid) and is_binary(s),
      do: pe_status(sid, s, p, ev)

  def protocol_events(%{"type" => "subagent_reconcile", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid),
    do: pe_reconcile(sid, p, ev)

  def protocol_events(%{"type" => "guard_decision", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid),
    do: pe_guard(sid, p, ev)

  def protocol_events(ev), do: injected_events(ev)

  defp pe_turn_end(type, sid, p, ev) do
    id = ev["id"] || p["id"]
    t = if is_map(p["turn"]), do: p["turn"], else: %{}
    error = if Turn.generic?(t["error"]), do: nil, else: t["error"]
    error = error || (type == "turn_failed" && Turn.reason_text(p, "turn_failed")) || nil
    outcome = t["outcome"] || outcome(type, error)
    error = if outcome == "errored", do: error || "turn errored with no reason recorded (#{type})", else: error
    at = ts(ev, p)
    base = %{"node" => sid, "ts" => at}
    plan = if is_map(t["auto_resume"]), do: t["auto_resume"], else: nil

    ended =
      Map.merge(base, %{
        "type" => "turn.ended",
        "id" => pid("turn.ended", id),
        "payload" => ended_payload(t, outcome, error, plan)
      })

    errs = turn_error_events(base, id, outcome, error, plan, t)
    [ended | errs] ++ settle_report(sid, id, at, outcome, t, p) ++ turn_cost_events(base, id, t)
  end

  defp ended_payload(t, outcome, error, plan) do
    payload =
      %{
        "outcome" => outcome,
        "last_text_excerpt" => truncate(t["last_text"] || "", 300),
        "duration_s" => t["duration_s"],
        "tools_used" => t["tools_used"] || [],
        "cost_delta_usd" => t["cost_delta_usd"],
        "nudged" => nil
      }
      |> maybe("tokens", t["tokens"])
      |> maybe("error", error)
      # C24/C26: who stopped it, a send-now interruption, harness retries, an agent-declared quiet turn
      |> maybe("stopped_by", t["stopped_by"])
      |> maybe("interrupted_by", t["interrupted_by"])
      |> maybe("retried", t["retried"])
      |> then(fn pl ->
        if t["quiet"] == true, do: Map.merge(pl, %{"quiet" => true, "turn_kind" => "housekeeping"}), else: pl
      end)

    payload = if error, do: Map.put(payload, "error_class", classify_error(error).cls), else: payload
    # the auto-resume plan (`Root.Server.turn_ended/3`) under turn.auto_resume: while a resume is
    # scheduled the error stays hub-only until notify; without a plan it reaches Lili at once
    if plan && plan["in_s"],
      do:
        Map.put(payload, "auto_resume", %{
          "attempt" => (plan["attempts"] || 0) + 1,
          "in_s" => plan["in_s"],
          "max" => plan["max"]
        }),
      else: payload
  end

  defp turn_error_events(base, id, outcome, error, plan, t) do
    if outcome == "errored" and (plan == nil or plan["notify"] != false) do
      info = classify_error(error)
      at = base["ts"]

      [
        Map.merge(base, %{
          "type" => "turn.error",
          "id" => pid("turn.error", id),
          "takeaway" => truncate("turn failed: #{error}", 120),
          "payload" => %{
            "error" => error,
            "retryable" => info.retryable,
            "error_class" => info.cls,
            "label" => info.label,
            "auto_retrying" => (plan && plan["auto_retrying"]) == true,
            "attempts" => (plan && plan["attempts"]) || 0,
            "since" => (plan && plan["since"]) || at,
            "retried" => (is_map(t["retried"]) && t["retried"]["count"]) || 0
          }
        })
      ]
    else
      []
    end
  end

  defp turn_cost_events(base, id, t) do
    ctx =
      case t["context"] do
        %{"tokens" => tok} = c -> %{"context_tokens" => tok, "context_window" => c["context_window"]}
        _ -> %{}
      end

    case t["cost"] do
      %{"cost_usd" => c} = cm when is_number(c) ->
        [
          Map.merge(base, %{
            "type" => "session.status",
            "id" => pid("session.status", id),
            "payload" => Map.merge(Map.take(cm, ~w(cost_usd cost_by_model tokens)), ctx)
          })
        ]

      _ when ctx != %{} ->
        [Map.merge(base, %{"type" => "session.status", "id" => pid("session.status", id), "payload" => ctx})]

      _ ->
        []
    end
  end

  # C40: a session whose launch failed for good: turn.error + an errored report (not for the root)
  defp pe_launch_failed(sid, p, ev) do
    id = ev["id"] || p["id"]
    at = ts(ev, p)
    err = "launch failed: #{text(p["reason"])}"
    info = classify_error(err)
    base = %{"node" => sid, "ts" => at}

    terr =
      Map.merge(base, %{
        "type" => "turn.error",
        "id" => pid("turn.error", id),
        "takeaway" => truncate(err, 120),
        "payload" => %{
          "error" => err,
          "retryable" => info.retryable,
          "error_class" => info.cls,
          "label" => info.label,
          "auto_retrying" => false,
          "attempts" => 0,
          "since" => at,
          "retried" => 0
        }
      })

    rep =
      Map.merge(base, %{
        "type" => "session.reported",
        "id" => pid("session.reported", id),
        "payload" =>
          %{"session" => sid, "reason" => "errored", "takeaway" => truncate(err, 400), "ask_ids" => [], "at" => at}
          |> maybe("name", p["name"])
      })

    if p["role"] in ["root", "manager"], do: [terr], else: [terr, rep]
  end

  # a working session's context usage (and running cost) between turn ends, throttled by Session.Server
  defp pe_context(sid, tok, p, ev) do
    pl = %{"context_tokens" => tok} |> maybe("context_window", p["context_window"])

    pl =
      case p["cost"] do
        %{"cost_usd" => c} = cm when is_number(c) -> Map.merge(pl, Map.take(cm, ~w(cost_usd cost_by_model tokens)))
        _ -> pl
      end

    [
      %{
        "node" => sid,
        "ts" => ts(ev, p),
        "type" => "session.status",
        "id" => pid("session.status", ev["id"] || p["id"]),
        "payload" => pl
      }
    ]
  end

  # J9: pending inputs (steers awaiting injection + queued follow-ups)
  defp pe_queue_update(sid, p, ev) do
    n = length(List.wrap(p["steering"])) + length(List.wrap(p["follow_up"]))

    [
      %{
        "node" => sid,
        "ts" => ts(ev, p),
        "type" => "session.status",
        "id" => pid("session.status", ev["id"] || p["id"]),
        "payload" => %{"pending_inputs_count" => n}
      }
    ]
  end

  # J13/J14/B44: an applied model / thinking switch (TS polianka_setting_applied) updates the session row.
  # A change jcode made (model_change, not the silent first report) also sets the row thinking to the level it runs,
  # so a queued effort that jcode applies later still reaches the row (jcode is the source of truth).
  # The first report and a repeated "applied" never write thinking: a jcode default must not overwrite the stored
  # choice before the hub's own replay of it lands.
  defp pe_model(sid, p, ev) do
    pl = %{} |> maybe("model", p["model"]) |> maybe("thinking", applied_thinking(ev, p))

    status =
      if pl == %{},
        do: [],
        else: [
          %{
            "node" => sid,
            "ts" => ts(ev, p),
            "type" => "session.status",
            "id" => pid("session.status", ev["id"] || p["id"]),
            "payload" => pl
          }
        ]

    effort =
      if is_binary(p["level"]),
        do: [
          %{
            "node" => sid,
            "ts" => ts(ev, p),
            "type" => "session.effort",
            "id" => pid("session.effort", ev["id"] || p["id"]),
            "payload" => %{"effort" => p["level"], "model" => p["model"], "origin" => "jcode", "outcome" => "reported"}
          }
        ],
        else: []

    status ++ effort
  end

  defp applied_thinking(%{"type" => "model_change"}, %{"silent" => true}), do: nil

  defp applied_thinking(%{"type" => "model_change"}, %{"level" => level}) when is_binary(level),
    do: Polianka.Jcode.Effort.from_wire(level)

  defp applied_thinking(_ev, _p), do: nil

  # C37/C38: the session's run status (Session.Server emit_status via Tools.SessionStatus)
  defp pe_status(sid, s, p, ev) do
    [
      %{
        "node" => sid,
        "ts" => ts(ev, p),
        "type" => "session.status",
        "id" => pid("session.status", ev["id"] || p["id"]),
        "payload" => %{"status" => s, "status_detail" => p["status_detail"]} |> maybe("turn_start", p["turn_start"])
      }
    ]
  end

  # C20: a relaunched daemon's bg tasks / swarm members are gone (subagent.reconcile live=[])
  defp pe_reconcile(sid, p, ev) do
    [
      %{
        "node" => sid,
        "ts" => ts(ev, p),
        "type" => "subagent.reconcile",
        "id" => pid("subagent.reconcile", ev["id"] || p["id"]),
        "payload" => %{
          "node" => sid,
          "live" => List.wrap(p["live"]),
          "at" => p["at"] || ts(ev, p),
          "reason" => p["reason"]
        }
      }
    ]
  end

  # X7 (TS guardrt emitDecision, root holdOrReadOnly): a blocked tool-gate call
  defp pe_guard(sid, p, ev) do
    tool = if is_binary(p["tool"]), do: p["tool"], else: ""
    reason = text(p["reason"] || "blocked")
    check = p["check"] || "policy"

    [
      %{
        "node" => sid,
        "ts" => ts(ev, p),
        "type" => "guard.decision",
        "id" => pid("guard.decision", ev["id"] || p["id"]),
        "takeaway" => truncate("blocked #{tool}: #{reason}", 200),
        "payload" => %{
          "node" => sid,
          "tool" => tool,
          "tool_call_id" => p["tool_call_id"],
          "check" => check,
          "class" => nil,
          "targets" => [],
          "decision" => p["decision"] || "blocked",
          "ask" => nil,
          "cmd_excerpt" => p["cmd_excerpt"] || "",
          "why" => %{"summary" => truncate(reason, 300), "by" => "rule", "rule" => check}
        }
      }
    ]
  end

  # J2: the session injected Lili's message into its turn (the `user` row carrying her cmd_id): the
  # command is delivered whatever "queued"/"held" mark the edge wrote or has yet to write
  defp injected_events(%{"type" => "user", "payload" => %{"sid" => sid, "cmd_id" => cid} = p} = ev)
       when is_binary(sid) and is_binary(cid) do
    [
      %{
        "node" => sid,
        "ts" => ts(ev, p),
        "type" => "input.delivered",
        "id" => pid("input.delivered", "injected:" <> cid),
        "payload" => %{"node" => sid, "cmd_id" => cid, "how" => "injected", "at" => ts(ev, p)}
      },
      # the agent has the message in its turn: that is what `read` means (`new_turn` false = a steer into a running turn)
      %{
        "node" => sid,
        "ts" => ts(ev, p),
        "type" => "turn.started",
        "id" => pid("turn.started", "input:" <> cid),
        "payload" => %{
          "node" => sid,
          "cmd_id" => cid,
          "input_id" => cid,
          "at" => ts(ev, p),
          "new_turn" => p["new_turn"] != false
        }
      }
    ]
  end

  defp injected_events(_), do: []

  # C33 (TS children.onSettled): a turn that did not reach its parent itself (contact_parent) reports
  # at settle: interim `waiting` when a done turn waits on something (D65 waitingWhy, G8 quiet),
  # else the outcome; never after a send-now interruption
  defp settle_report(sid, id, at, outcome, t, p) do
    contacted = Enum.any?(t["tools_used"] || [], &(&1 in ["contact_parent", "session_report"]))

    why =
      if outcome == "done",
        do:
          if(t["quiet"] == true, do: "nothing (housekeeping)", else: Polianka.Root.Settle.waiting_why(settle_input(t)))

    reason =
      cond do
        not is_map(p["turn"]) -> nil
        # an auto-resume is scheduled: the session is not settled yet
        is_map(t["auto_resume"]) and t["auto_resume"]["in_s"] != nil -> nil
        contacted or t["interrupted_by"] != nil or t["role"] in ["root", "manager"] -> nil
        why != nil -> "waiting"
        outcome in ~w(done errored aborted) -> outcome
        true -> nil
      end

    if reason do
      tk =
        if outcome == "errored",
          do: if(Turn.generic?(t["error"]), do: nil, else: t["error"]) || Turn.reason_text(p, "turn end"),
          else: t["last_text"] || ""

      pl =
        %{"session" => sid, "reason" => reason, "takeaway" => truncate(to_string(tk), 400), "ask_ids" => [], "at" => at}
        |> maybe("waiting_for", why)
        |> maybe("name", t["name"])
        |> maybe("stopped_by", t["stopped_by"])

      [%{"node" => sid, "ts" => at, "type" => "session.reported", "id" => pid("session.reported", id), "payload" => pl}]
    else
      []
    end
  end

  # D65 signals carried on turn.settle (Session.Server.settle_signals/2) + the final text
  defp settle_input(t) do
    sg = if is_map(t["settle"]), do: t["settle"], else: %{}

    %{
      "finalReport" => sg["final_report"] == true,
      "watches" => sg["watches"],
      "asks" => sg["asks"],
      "kids" => sg["kids"],
      "replies" => sg["replies"],
      "text" => t["last_text"]
    }
  end

  defp outcome("turn_stopped", _), do: "aborted"
  defp outcome("turn_failed", _), do: "errored"
  defp outcome(_, nil), do: "done"
  defp outcome(_, _), do: "errored"

  defp pid(_, nil), do: nil
  defp pid(kind, id), do: kind <> ":" <> id

  defp truncate(s, n) do
    s = text(s)
    if String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s
  end

  # runtime/errors.ts RULES, in order
  @error_rules [
    {~r/context[_ ](length|window|overflow)|prompt is too long|too many tokens|maximum context|exceeds the (context|limit)|input is too long/i,
     "context", "context length", false},
    {~r/insufficient_quota|quota exceeded|out of budget|billing|usage limit (reached|exceeded)|monthly usage limit|available balance/i,
     "quota", "usage limit", false},
    {~r/\b429\b|rate[_ -]?limit|too many requests|resourceexhausted/i, "rate_limit", "rate limit", true},
    {~r/\b529\b|overloaded/i, "overloaded", "overloaded", true},
    {~r/\b40[13]\b|unauthori[sz]ed|authentication|invalid[_ ]api[_ ]key|oauth|forbidden|permission[_ ]denied/i, "auth",
     "authentication", false},
    {~r/\b(400|413|422)\b|invalid[_ ]request|bad request/i, "bad_request", "bad request", false},
    {~r/\b5\d\d\b|internal.?error|server.?error|bad gateway|service.?(is.?)?(temporarily.?)?unavailable|gateway timeout|provider returned (an )?error|upstream.?(request failed|connect)|unable to forward/i,
     "server", "server error", true},
    {~r/EAI_AGAIN|ECONNRESET|ECONNREFUSED|ENOTFOUND|ETIMEDOUT|EPIPE|socket hang up|connection.?(error|lost|refused)|other side closed|fetch failed|getaddrinfo|network|WebSocket|terminated|stream (was interrupted|ended|disconnected)|ended without|cut short/i,
     "network", "network", true},
    {~r/timed out|timeout/i, "timeout", "timeout", true}
  ]

  @doc "TS classifyError: `%{cls, label, retryable}` for an error message."
  def classify_error(e) do
    e = text(e)

    Enum.find_value(@error_rules, %{cls: "other", label: "error", retryable: false}, fn {re, cls, label, r} ->
      if Regex.match?(re, e), do: %{cls: cls, label: label, retryable: r}
    end)
  end

  defp broadcast(topic, msg) do
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, topic, msg)
    :ok
  end
end
