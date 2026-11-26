defmodule Polianka.Harness.Jcode.Requests do
  @moduledoc """
  The jcode wire bodies of `Polianka.Harness.Session` and `Polianka.Harness.Control`: what a session server and the
  edge runtime ask in terms of a message, a steer or a stop, spelled as jcode requests here and nowhere else.
  """
  import Kernel, except: [send: 2]
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Jcode.Conn
  alias Polianka.Session.Server.Msg

  # ------------------------------------------------------------ Session (conn + session id from `d`)

  def send(d, msg), do: Conn.request(d.conn, send_body(d, msg), 5_000)

  def steer(d, msg, extra), do: Conn.cast(d.conn, steer_body(d, msg, extra))

  def tool_result(d, cid, output, nil),
    do: Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: output})

  def tool_result(d, cid, output, error),
    do: Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: output, error: error})

  def background_tool(d), do: Conn.cast(d.conn, %{req: "background_tool", session_id: d.jsid})

  def cancel_queued(d, client_ids),
    do: Conn.cast(d.conn, %{req: "cancel_soft_interrupts", session_id: d.jsid, client_ids: client_ids})

  def history(%{conn: c, jsid: j}), do: Conn.request(c, %{req: "get_history", session_id: j}, 5_000)

  def peek(d, limit), do: Conn.request(d.conn, %{req: "peek_session", session_id: d.jsid, limit: limit}, 5_000)

  def mark_saved(d, label),
    do: Conn.request(d.conn, %{req: "set_session_saved", session_id: d.jsid, saved: true, label: label}, 5_000)

  def configure_tools(d, tools),
    do: Conn.request(d.conn, %{req: "configure_tools", session_id: d.jsid, tools: tools}, 5_000)

  # a control body (see below) addressed to the session: fire and forget, or request/reply
  def control(d, body), do: Conn.cast(d.conn, Map.put(body, :session_id, d.jsid))

  def ask(d, body) do
    body =
      if Map.has_key?(body, :session_id),
        do: Map.reject(body, fn {k, v} -> k == :session_id and v == nil end),
        else: Map.put(body, :session_id, d.jsid)

    Conn.request(d.conn, body, 5_000)
  end

  def epoch(d), do: Acks.epoch(d)

  def send_body(d, msg),
    do:
      %{req: "send_message", session_id: d.jsid, content: Msg.wire_text(msg)}
      |> Msg.with_images(msg)
      |> Msg.with_reminder(msg)
      |> Msg.with_display()
      |> Acks.tag(msg, d)

  def steer_body(d, m, extra),
    do:
      Map.merge(
        %{req: "soft_interrupt", session_id: d.jsid, content: Msg.wire_text(m), urgent: steer_urgent?(m)},
        extra
      )
      |> Msg.with_images(m)
      |> Acks.tag(m, d)

  # H1: a human steer must not wait for the whole tool round: urgent makes jcode take it at the next
  # tool boundary (remaining tools of the round are skipped, the turn is not cancelled). System
  # notices (bg-task, resume) stay polite and join after the round.
  def steer_urgent?(%{"actor" => a}) when a in ["human", "lili"], do: true
  def steer_urgent?(_), do: false

  # ------------------------------------------------------------ Control (bodies for Session.request)

  def abort(nil), do: %{req: "cancel"}
  def abort(by), do: %{req: "cancel", stopped_by: by}

  def steer_text(text, urgent), do: %{req: "soft_interrupt", content: text, urgent: urgent}

  def clear, do: %{req: "clear"}

  def cancel_all_queued, do: %{req: "cancel_soft_interrupts"}

  def set_model(spec), do: %{req: "set_model", model: spec}

  def set_effort(level), do: %{req: "set_reasoning_effort", effort: level}

  # C24: a cancel may name who stopped the turn (turn.ended.stopped_by); jcode never sees it
  def pop_stopped_by(body), do: Map.pop(body, :stopped_by)

  def compact, do: %{req: "compact"}

  def history, do: %{req: "get_history"}

  # a message that asks for no reply (a notice the session only records)
  def send_quiet(text), do: %{req: "send_message", content: text, no_reply: true}

  # what a switch body sets: the provider-qualified model spec, or the effort level
  def setting(%{req: "set_model", model: m}), do: m
  def setting(%{req: "set_reasoning_effort", effort: e}), do: e
  def setting(_), do: nil

  def kind(%{req: "set_model"}), do: :set_model
  def kind(%{req: "set_reasoning_effort"}), do: :set_effort
  def kind(%{req: "cancel"}), do: :abort
  def kind(%{req: "cancel_soft_interrupts"} = body) when not is_map_key(body, :client_ids), do: :cancel_all_queued
  def kind(%{req: "cancel_soft_interrupts"}), do: :cancel_queued
  def kind(_), do: :other
end
