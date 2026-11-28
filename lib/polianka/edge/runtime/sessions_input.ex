defmodule Polianka.Edge.Runtime.SessionsInput do
  @moduledoc """
  Lili's input to sessions for the edge runtime: the abort/stopped_by control, the human-input gates, the
  input.received / input.delivered events, the muted trace line to the topic manager and the named-children
  notes. Split out of Sessions, which delegates the public entry points.
  """
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1]
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Confirm
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Sessions

  @live ~w(starting live)
  # TS root.ts:1166-1171 + traceToManager (root.ts:4542): Lili's direct message to a child also reaches the
  # topic manager as a muted, passive line `trace: Lili → <name> "<text>" [<ref>]`. It never wakes the
  # manager: the line is a next-turn note (add_note) and a transcript row (custom, custom_type polianka.trace
  # on the manager). Once per command: a replay with the same command id adds nothing.
  @trace_chars 200

  # TS stopped_by: Lili's abort of a working session parks agent deliveries until she speaks again
  @doc false
  def human_control(st, sid, r, c) do
    human? = c["actor"] in [nil, "human", "lili"]
    s = row(st, sid)
    send_now? = r["send_now"] == true

    case r["type"] do
      "abort" when human? and not send_now? ->
        if match?(%{status: :working}, Answers.safe_info(Runtime.mod(st), sid)) do
          by =
            reject_nil(%{
              "by" => "lili",
              "via" => c["via"],
              "at" => System.os_time(:millisecond),
              "cmd" => c["cmd_id"] || c["id"]
            })

          Runtime.publish(st, s, "control.applied", %{
            "cmd" => by["cmd"],
            "op" => "abort",
            "node" => sid,
            "affected" => [sid],
            "initiator" => c["actor"],
            "stopped_by" => by
          })

          Runtime.update(st, sid, %{"stopped_by" => by})
        else
          st
        end

      t when human? and t in ["prompt", "follow_up", "steer", nil] ->
        if s["stopped_by"], do: Sessions.flush_held(Runtime.update(st, sid, %{"stopped_by" => nil}), sid), else: st

      _ ->
        st
    end
  end

  # Lili's prompt reaches the session's human-input gates before the send (hub_session, hub_delegate)
  @doc false
  def note_human(st, sid, r, c) do
    m = Runtime.mod(st)

    if is_map(row(st, sid)) and is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and
         is_binary(r["message"]) and
         c["actor"] in [nil, "human", "lili"] do
      # a cast when possible: a busy session server must not stall the runtime (and every send behind it)
      cond do
        function_exported?(m, :note_human_async, 2) ->
          m.note_human_async(sid, r["message"])

        function_exported?(m, :note_human, 2) ->
          try do
            m.note_human(sid, r["message"])
          catch
            _, _ -> :error
          end

        true ->
          :ok
      end
    end
  end

  # R2/R3: Lili's prompt is recorded (input.received closes her open reports) and its hand-off
  # to the daemon confirmed (input.delivered)
  @doc false
  def input_events(st, sid, r, c, cid, opts \\ []) do
    case input_publish(st, sid, r, c, cid, opts) do
      nil -> st
      s -> input_book(st, s, r, cid)
    end
  end

  # input.received then input.delivered for one of Lili's messages (publish is non-blocking); nil otherwise.
  # opts: how (the delivery state) and reason (the busy reason jcode gave, for a queued input)
  @doc false
  def input_publish(st, sid, r, c, cid, opts \\ []) do
    s = row(st, sid)
    how = Keyword.get(opts, :how)
    reason = Keyword.get(opts, :reason)

    if s && r["type"] in ["prompt", "follow_up", "steer", nil] && is_binary(r["message"]) &&
         c["actor"] in [nil, "human", "lili"] do
      base = reject_nil(%{"node" => sid, "cmd" => cid, "via" => c["via"]})
      received = Map.merge(base, %{"actor" => "human", "kind" => r["type"] || "prompt", "text" => r["message"]})

      delivered =
        Map.merge(base, %{"how" => how || if(Sessions.held?(st, sid), do: "held", else: r["type"] || "prompt")})

      # E3: a queued input says why it waits (the busy reason jcode gave), so a queue can be told apart later
      delivered = if reason, do: Map.put(delivered, "reason", reason), else: delivered

      Runtime.publish(st, s, "input.received", received)
      Runtime.publish(st, s, "input.delivered", delivered)
      s
    else
      if p = Confirm.delivered(s, r, c, cid, how), do: Runtime.publish(st, s, "input.delivered", p)
      nil
    end
  end

  # runtime-side bookkeeping for a delivered message: a manager's named-children notes, then the trace line
  @doc false
  def input_book(st, s, r, cid) do
    if s["role"] in ["manager", "root"], do: note_named(st, s, r["message"])
    trace_to_topic(st, s, r, cid)
  end

  @doc false
  def trace_to_topic(st, s, r, cid) do
    root = Roots.topic_root(st, s["topic"])
    text = r["message"] |> String.replace(~r/\s+/u, " ") |> String.trim()
    key = if cid, do: to_string(cid)

    cond do
      root == nil or s["role"] in ["manager", "root"] ->
        st

      text == "" or trace_hidden?(text) ->
        st

      key != nil and key in (root["trace_seen"] || []) ->
        st

      true ->
        name = (s["name"] || s["id"]) |> to_string() |> String.replace(~r/\s+/u, "-")
        said = if String.length(text) > @trace_chars, do: String.slice(text, 0, @trace_chars) <> "…", else: text
        line = ~s(trace: Lili → #{name} "#{said}") <> if(key, do: " [#{key}]", else: "")
        at = DateTime.utc_now() |> DateTime.to_iso8601()

        row = %{
          "id" => "tr_" <> (key || Integer.to_string(System.unique_integer([:positive]))),
          "custom_type" => "polianka.trace",
          "text" => line,
          "ts" => at,
          "ref" => s["id"]
        }

        pub = fn -> Runtime.publish(st, root, "custom", row) end
        if is_function(st.o[:publish], 3) or st.o[:deliver] == :inline, do: pub.(), else: Runtime.background(pub)
        st = Notes.add_note(st, root["id"], "trace", line)

        if key,
          do: Runtime.update(st, root["id"], %{"trace_seen" => Enum.take((root["trace_seen"] || []) ++ [key], -200)}),
          else: st
    end
  end

  # the sender's own button and hub-written texts are not traced (TS isButtonPress); notes.ex hides the same prefixes
  @doc false
  def trace_hidden?(t), do: String.starts_with?(t, ["[polianka", "Resume your task.", "rejected \""])

  # R2 (root.ts noteNamedSessions): Lili naming a live child in a manager message gets that child a passive note
  @doc false
  def note_named(st, mgr, text) do
    gist = text |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 140)

    for id <- named_children(st, mgr["topic"], mgr["id"], text),
        do:
          Runtime.host_note(
            st,
            Runtime.mod(st),
            id,
            ~s([polianka] Lili said to the manager, naming you: "#{gist}"),
            false
          )
  end

  @doc false
  def human_actor?(c), do: c["actor"] in ["human", "lili"]

  @doc false
  def delegated?(a), do: a["actor"] == "manager" and a["via"] == "delegation"

  @doc false
  def named_children(st, topic, mgr_id, text),
    do: Confirm.named_children(Map.values(rows(st)), topic, mgr_id, text, @live)
end
