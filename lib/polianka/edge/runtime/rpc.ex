defmodule Polianka.Edge.Runtime.Rpc do
  @moduledoc false
  require Logger
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Answers, Cmd, Models}

  @doc false
  def sync(server, cmd, r) do
    case GenServer.call(server, {:live_session, cmd}, Runtime.call_ms()) do
      {:error, e} -> e
      :record -> Cmd.call_cmd(server, cmd)
      {:ok, sid, m, s} ->
        if function_exported?(m, :call, 3) do
          req = fn body -> call_when_connected(m, sid, body, System.monotonic_time(:millisecond) + connect_wait_ms()) end
          ctx = %{sid: sid, info: fn -> Answers.safe_info(m, sid) end, stored: s,
            store: fn choice, origin -> GenServer.call(server, {:stored_choice, sid, choice, origin}, Runtime.call_ms()) end,
            clear: fn -> if function_exported?(m, :clear_queue, 1), do: m.clear_queue(sid), else: {:error, :unsupported} end}
          Map.put(Runtime.sync_rpc_result(r, req, ctx), "session", sid)
        else
          # a session module without request->reply: the old fire-and-forget path
          Cmd.call_cmd(server, cmd)
        end
    end
  end

  # A switch picked while the session is still connecting (a fresh start takes seconds) waits for the
  # connection instead of answering "not applied": the choice is never lost to a session that was not up yet.
  @doc false
  def call_when_connected(m, sid, body, deadline, any? \\ false) do
    case m.call(sid, body, sync_timeout(body)) do
      {:error, {:not_connected, s}} = e when s in [:connecting, :errored] and (any? or (is_map_key(body, :req) and body.req in ["set_model", "set_reasoning_effort"])) ->
        if System.monotonic_time(:millisecond) >= deadline do
          e
        else
          Process.sleep(Polianka.Config.get(:restore_model_poll_ms))
          call_when_connected(m, sid, body, deadline, any?)
        end
      other -> other
    end
  end

  @doc false
  def connect_wait_ms, do: Polianka.Config.get(:switch_connect_wait_ms)

  # a switch sent during a turn is answered when jcode applies it (its next provider request): past this
  # it is reported queued. An idle jcode answers in a few ms; a busy one never does before its next
  # request, so waiting long only delayed the answer (model + thinking took 6 s, past the hub's 5 s edge
  # limit, and the picker showed a failure for a switch that did apply).
  @doc false
  def sync_timeout(%{req: r}) when r in ["set_model", "set_reasoning_effort"], do: switch_reply_ms()
  def sync_timeout(_), do: 2_000

  @doc false
  def switch_reply_ms, do: Polianka.Config.get(:switch_reply_ms)

  @doc false
  def rpc(st, s, r, cid \\ nil, actor \\ nil) do
    m = Runtime.mod(st)
    id = s["id"]
    # a hub command with no agent actor is Lili's: the session server marks it "[Lili · time]"
    actor = if actor in [nil, "lili"] and is_binary(cid), do: "human", else: actor
    # the hub command id lands on the durable user event (the transcript shows the prompt once);
    # the actor ("human" when Lili sent it) feeds the human-only tool checks (hub_delegate, hub_session)
    imgs = if is_map(r) and is_list(r["images"]) and r["images"] != [], do: r["images"]
    rem = if is_map(r) and is_binary(r["reminder"]) and r["reminder"] != "", do: r["reminder"]
    send = fn msg ->
      cond do
        (is_binary(cid) or is_binary(actor) or imgs != nil or rem != nil) and function_exported?(m, :send_message, 3) ->
          m.send_message(id, msg, cmd_id: cid, actor: actor, images: imgs, reminder: rem)
        rem != nil -> m.send_message(id, rem <> "\n\n" <> msg)
        true -> m.send_message(id, msg)
      end
    end
    results = for req <- Runtime.rpc_requests(r) do
      case req do
        {:send, msg} when is_binary(msg) -> send.(msg)
        {:follow_up, msg} when is_binary(msg) ->
          if function_exported?(m, :send_message, 3),
            do: m.send_message(id, msg, cmd_id: cid, actor: actor, images: imgs, reminder: rem, after_turn: true),
            else: send.(msg)
        {:steer, msg} when is_binary(msg) ->
          cond do
            (is_binary(cid) or is_binary(actor) or imgs != nil) and function_exported?(m, :steer, 3) -> m.steer(id, msg, cmd_id: cid, actor: actor, images: imgs)
            function_exported?(m, :steer, 2) -> m.steer(id, msg)
            match?(%{status: :idle}, Answers.safe_info(m, id)) -> send.(msg)
            true -> m.request(id, %{req: "soft_interrupt", content: msg, urgent: false})
          end
        # a switch waits for the session's connection (a raw request sent while it connects was dropped)
        {:request, %{req: rq} = body} when rq in ["set_model", "set_reasoning_effort"] ->
          res = request_when_connected(m, id, body, System.monotonic_time(:millisecond) + connect_wait_ms())
          if rq == "set_reasoning_effort", do: Models.log_effort(st, s, body.effort, r["origin"] || "switch", Models.effort_outcome(res))
          res
        {:request, body} -> m.request(id, body)
        # Send now (TS sendNow): queued follow-ups go in urgently, the turn is never cancelled
        :send_now -> if function_exported?(m, :send_now, 1), do: m.send_now(id), else: Logger.warning("edge runtime: rpc #{id} send_now unsupported")
        other -> Logger.warning("edge runtime: rpc #{id} skipped #{inspect(other)}")
      end
    end
    # the first failure decides (Outbox retries :noproc/:errored/:timeout until the session is back)
    Enum.find(results, :ok, &match?({:error, _}, &1))
  end

  @doc false
  def request_when_connected(m, sid, body, deadline) do
    r = try do m.request(sid, body) catch k, e -> {:error, {k, e}} end

    case r do
      {:error, {:not_connected, _}} = e -> retry_request(m, sid, body, deadline, e)
      {:error, {:exit, {:noproc, _}}} = e -> retry_request(m, sid, body, deadline, e)
      r -> r
    end
  end

  @doc false
  def retry_request(m, sid, body, deadline, e) do
    if System.monotonic_time(:millisecond) >= deadline do
      e
    else
      Process.sleep(Polianka.Config.get(:restore_model_poll_ms))
      request_when_connected(m, sid, body, deadline)
    end
  end
end
