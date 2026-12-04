defmodule Polianka.Session.Server.Fanout do
  @moduledoc "Live fanout of session events and status/ask-card emission."

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Metrics
  alias Polianka.Session.Server
  alias Polianka.Session.Server.{ToolSetup, Turns}

  @ask_tools ~w(polianka_ask ask_user)

  # bugs.md #6: a card for the blocking ask tool call, linked by `call_id` (its call_key), so an
  # answer to this card resolves exactly this call and an answer to any other card never does
  @doc false
  def ask_card(d, cid, ev) do
    inp = if is_map(ev["input"]), do: ev["input"], else: %{}
    key = ToolSetup.call_key(d, cid)
    q = inp["question"] || inp["title"] || inp["takeaway"] || "a question"
    opts = for o <- List.wrap(inp["options"]), o = opt(o), o != nil, do: o

    %{
      "id" => Server.ask_card_id(key),
      "node" => d.id,
      "session" => d.id,
      "status" => "open",
      "kind" => "question",
      "takeaway" => trunc_line(to_string(q), 200),
      "body" => inp["body"] || inp["context"],
      "options" => opts,
      "allow_free_text" => true,
      "blocking" => true,
      "call_id" => key,
      "tool" => ev["name"]
    }
    |> Map.reject(fn {_, v} -> v in [nil, []] end)
  end

  def opt(o) when is_binary(o), do: %{"id" => o, "label" => o}

  def opt(%{} = o) do
    l = o["label"] || o["id"] || o["value"]
    if is_binary(l), do: %{"id" => to_string(o["id"] || l), "label" => l}
  end

  def opt(_), do: nil

  def emit_ask_card(d, cid, ev) do
    if Polianka.Locality.local?(Polianka.Edge.Runtime) do
      card = ask_card(d, cid, ev)
      HostDeps.emit("ask.created", d.id, card, card["takeaway"])
    end
  rescue
    e -> Logger.warning("session #{d.id}: ask card not emitted: #{Exception.message(e)}")
  catch
    _, _ -> :ok
  end

  def fanout(d, ev) do
    {d, ev} = Turns.turn_track(d, ev)
    adopt_run(d, ev)
    d = context_publish(d, ev)
    n = d.published
    d = publish(d, ev)
    d = emit_status(d, ev)
    for {_, p} <- d.subs, do: send(p, {:session_event, d.id, ev})
    Metrics.stream(d.id, ev)
    # live view of the node page (text deltas, tool events, ...); best effort, never blocks
    # a text delta that went to the link is relayed to the page by core (once, coalesced)
    relayed = ev["ev"] == "text_delta" and d.published > n

    if not relayed and Polianka.Locality.core_pubsub?(),
      do: Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> d.id, {:stream, d.id, ev})

    # on a topic node the page is on the hub: the link carries the live tool events there; a published text delta
    # reaches it once, coalesced, through Delta.flush (relaying it here too doubled every chunk on the hub page)
    unless relayed, do: Polianka.Events.LiveOut.relay(d.id, ev)
    d
  end

  # jcode's own applied model and level (a change, a thinking-only change or an applied request; never the silent first
  # report of a spawn) go into the edge's stored row, so a relaunch replays what jcode runs (model-effort-one-truth)
  @doc false
  def adopt_run(d, %{"ev" => ev} = e) when ev in ["model_change", "applied"] do
    if e["silent"] == true do
      :ok
    else
      attrs = Map.reject(%{"model" => e["model"], "thinking" => adopt_level(e["level"])}, fn {_, v} -> is_nil(v) end)
      HostDeps.adopt(d.id, attrs)
    end
  end

  def adopt_run(_d, _ev), do: :ok

  defp adopt_level(l) when is_binary(l), do: Polianka.Jcode.Effort.from_wire(l)
  defp adopt_level(_), do: nil

  # the composer's context usage while a turn runs (turn.ended only sets it when the turn ends): a
  # token_usage that moves it publishes a throttled "context" link event -> session.status
  def context_publish(d, %{"ev" => "token_usage"}) do
    case Map.get(d, :turn) do
      %Polianka.EdgeLink.Native.Turn{} = t ->
        case Polianka.EdgeLink.Native.Turn.context_due(t, Map.get(d, :ctx_last), System.monotonic_time(:millisecond)) do
          {c, last} ->
            ev = %{
              "ev" => "context",
              "id" => "#{d.jsid}:context:#{System.system_time(:millisecond)}",
              "tokens" => c["tokens"],
              "context_window" => c["context_window"],
              "cost" => Polianka.EdgeLink.Native.Cost.stats(t.cost)
            }

            d |> Map.put(:ctx_last, last) |> publish(ev)

          nil ->
            d
        end

      _ ->
        d
    end
  end

  def context_publish(d, _ev), do: d

  # C37/C38: the session row's working / waiting_ask / idle status and detail, computed by
  # Tools.SessionStatus at each turn transition and published only when it changes
  def emit_status(d, ev) do
    case status_for(d, ev) do
      nil ->
        d

      sd ->
        if sd == Map.get(d, :last_status), do: d, else: put_status(d, sd, ev["ev"] == "user")
    end
  end

  # A turn another client started on the daemon (a TUI) sends no prompt through us, and its first events
  # are often text, not a tool: the row turns working on its first turn activity, once per turn
  def emit_working(d) do
    case Map.get(d, :last_status) do
      {"working", _} -> d
      _ -> put_status(d, {"working", "thinking"}, true)
    end
  end

  # jcode reports idle while the row still shows a foreign turn: the row goes idle once (frames.ex foreign turn end)
  def emit_idle(d) do
    alias Polianka.Tools.SessionStatus
    sd = SessionStatus.compute(%{"status" => "idle"}, %{"autonomy" => if(Map.get(d, :on_hold) == true, do: "hold")})
    if Map.get(d, :last_status) == sd, do: d, else: put_status(d, sd)
  end

  # turn_start: this status opens a new turn (the user event), so a declared-done flag no longer holds
  def put_status(d, {st, det} = sd, turn_start \\ false) do
    n = Map.get(d, :status_seq, 0) + 1

    # the boot token keeps ids unique across a restart of this server (status_seq restarts at 0; the hub drops a repeated id)
    boot = Map.get(d, :status_boot) || System.os_time(:nanosecond)
    d = Map.put(d, :status_boot, boot)
    # C38: the board field this session knows (cost/context ride on turn.ended, posts/waits come from core,
    # autonomy from the runtime)
    d =
      publish(
        d,
        %{
          "ev" => "status",
          "id" => "#{d.jsid}:status:#{d.turns}:#{boot}.#{n}",
          "status" => st,
          "status_detail" => det,
          "sandbox_state" => if(Map.get(d, :sandbox) == nil, do: "off", else: "on")
        }
        |> then(fn e -> if turn_start, do: Map.put(e, "turn_start", true), else: e end)
      )

    d |> Map.put(:last_status, sd) |> Map.put(:status_seq, n)
  end

  @doc false
  # {status, detail} for an event that moves the session's run state, else nil (pure)
  def status_for(d, %{"ev" => kind} = ev) do
    alias Polianka.Tools.SessionStatus
    rec = %{"status" => "idle", "stopped_by" => ev["stopped_by"]}

    cond do
      kind == "user" ->
        SessionStatus.compute(rec, %{"active" => true, "detail" => "thinking"})

      kind == "tool_call" and ev["name"] in @ask_tools ->
        SessionStatus.compute(rec, %{"blocking_asks" => [%{"takeaway" => trunc_line(ask_question(ev), 100)}]})

      kind == "tool_start" and is_binary(ev["name"]) ->
        SessionStatus.compute(rec, %{"active" => true, "detail" => ev["name"]})

      kind in ~w(turn_done turn_failed turn_stopped) ->
        t = if is_map(ev["turn"]), do: ev["turn"], else: %{}
        rt = %{"last_takeaway" => last_takeaway(t), "autonomy" => if(Map.get(d, :on_hold) == true, do: "hold")}
        SessionStatus.compute(Map.put(rec, "stopped_by", t["stopped_by"]), rt)

      true ->
        nil
    end
  end

  def status_for(_d, _ev), do: nil

  defp ask_question(ev),
    do: Enum.find([get_in(ev, ["input", "question"]), get_in(ev, ["input", "title"])], "a question", &is_binary/1)

  defp last_takeaway(%{"last_text" => text}) when is_binary(text) do
    if String.trim(text) != "", do: trunc_line(text, 100)
  end

  defp last_takeaway(_turn), do: nil

  # the event path (Session.Emit -> Events.Sink): never wait on a store here, never keep a copy
  def publish(d, ev), do: Polianka.Session.Emit.publish(d, ev)

  @doc false
  defdelegate link_event(ev), to: Polianka.Events.Sink
end
