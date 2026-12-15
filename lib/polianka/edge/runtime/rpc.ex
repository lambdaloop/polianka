defmodule Polianka.Edge.Runtime.Rpc do
  @moduledoc false
  # Moved verbatim from Runtime (step 03): the checks below are disabled for the moved code, split planned in step 16.
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  require Logger
  alias Polianka.Edge.Router
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Cmd
  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.SyncRpc
  alias Polianka.Harness.H

  @doc false
  def sync(server, cmd, r) do
    case Router.call(server, cmd, {:live_session, cmd}, Runtime.call_ms()) do
      {:error, e} -> e
      :record -> Cmd.call_cmd(server, cmd)
      {:record, live} -> record_sync(server, cmd, r, live)
      {:ok, sid, m, s} -> live_sync(server, cmd, r, sid, m, s)
    end
  end

  # a model switch for a running session is checked against its catalog and login first, in the caller: a
  # refusal answers now and records nothing
  defp record_sync(server, cmd, r, {:ok, sid, m, s}) do
    case checked_model(m, sid, s, cmd, r) do
      {:ok, cmd} -> Cmd.call_cmd(server, cmd)
      {:error, why} -> why |> Polianka.Edge.Runtime.Util.err() |> Map.put("session", sid)
    end
  end

  defp record_sync(server, cmd, _r, _live), do: Cmd.call_cmd(server, cmd)

  defp live_sync(server, cmd, r, sid, m, s) do
    if function_exported?(m, :call, 3) do
      req = fn body ->
        call_when_connected(m, sid, body, System.monotonic_time(:millisecond) + connect_wait_ms())
      end

      ctx = %{
        sid: sid,
        info: fn -> Answers.safe_info(m, sid) end,
        stored: s,
        store: fn choice, origin ->
          Router.call(server, {:sid, sid}, {:stored_choice, sid, choice, origin}, Runtime.call_ms())
        end,
        clear: fn ->
          if function_exported?(m, :clear_queue, 1), do: m.clear_queue(sid), else: {:error, :unsupported}
        end
      }

      res =
        if switch_type?(r) and connecting?(m, sid, s),
          do: connecting_switch(server, m, sid, r, ctx),
          else: Runtime.sync_rpc_result(r, req, ctx)

      Map.put(res, "session", sid)
    else
      # a session module without request->reply: the old fire-and-forget path
      Cmd.call_cmd(server, cmd)
    end
  end

  # A short name ("sonnet") is resolved against the session's live catalog and an unknown one refused with the
  # valid list; a model whose provider has no login is refused after one auth refresh. A session still connecting
  # is not asked (its catalog is not up): the pick is recorded as is.
  @doc false
  def checked_model(m, sid, s, cmd, %{"type" => "set_model"} = r) do
    req = fn body ->
      call_when_connected(m, sid, body, System.monotonic_time(:millisecond) + connect_wait_ms())
    end

    if function_exported?(m, :call, 3) and not connecting?(m, sid, s) do
      given = SyncRpc.model_of(r)

      with {:ok, {p, id} = pair} <- SyncRpc.resolve_short(given, req),
           nil <- id && H.unavailable_after_auth_refresh(req, p, id, wait_ms: Polianka.Config.get(:auth_refresh_ms)) do
        {:ok, if(pair == given, do: cmd, else: put_model(cmd, "#{p}/#{id}"))}
      else
        {:error, why} -> {:error, why}
        why when is_binary(why) -> {:error, why}
      end
    else
      {:ok, cmd}
    end
  end

  def checked_model(_m, _sid, _s, cmd, _r), do: {:ok, cmd}

  # the command with its model replaced by the resolved "provider/id", wherever the command carries it
  defp put_model(%{"rpc" => r} = c, spec) when is_map(r), do: %{c | "rpc" => model_body(r, spec)}

  defp put_model(%{"args" => %{"rpc" => r}} = c, spec) when is_map(r),
    do: put_in(c, ["args", "rpc"], model_body(r, spec))

  defp put_model(%{"op" => op, "args" => a} = c, spec) when op in ["rpc", "send"] and is_map(a),
    do: %{c | "args" => model_body(a, spec)}

  defp put_model(%{"args" => a} = c, spec) when is_map(a),
    do: %{model_body(c, spec) | "args" => Map.drop(a, ~w(provider modelId model))}

  defp put_model(c, spec), do: model_body(c, spec)

  defp model_body(r, spec), do: r |> Map.drop(~w(provider modelId)) |> Map.put("model", spec)

  # A switch picked while the session is still connecting (a fresh start takes seconds) waits for the
  # connection instead of answering "not applied": the choice is never lost to a session that was not up yet.
  @doc false
  def call_when_connected(m, sid, body, deadline, any? \\ false) do
    wait? = any? or (is_map(body) and switch?(body))

    case m.call(sid, body, sync_timeout(body)) do
      {:error, {:not_connected, s}} = e when s in [:connecting, :errored] and wait? ->
        retry_connected(e, m, sid, body, deadline, any?)

      # a fresh start registers its session process a moment after its row is written: no process yet is not connected
      {:error, {:unavailable, _}} = e when any? ->
        retry_connected(e, m, sid, body, deadline, any?)

      other ->
        other
    end
  end

  defp retry_connected(e, m, sid, body, deadline, any?) do
    if System.monotonic_time(:millisecond) >= deadline do
      e
    else
      Process.sleep(Polianka.Config.get(:restore_model_poll_ms))
      call_when_connected(m, sid, body, deadline, any?)
    end
  end

  @doc false
  def connect_wait_ms, do: Polianka.Config.get(:switch_connect_wait_ms)

  # a switch sent during a turn is answered when jcode applies it (its next provider request): past this
  # it is reported queued. An idle jcode answers in a few ms; a busy one never does before its next
  # request, so waiting long only delayed the answer (model + thinking took 6 s, past the hub's 5 s edge
  # limit, and the picker showed a failure for a switch that did apply).
  @doc false
  def sync_timeout(body), do: if(switch?(body), do: switch_reply_ms(), else: 2_000)

  defp switch?(body), do: H.kind(body) in [:set_model, :set_effort]

  @doc false
  def switch_type?(r), do: is_map(r) and r["type"] in ["set_model", "set_thinking_level"]

  # A switch picked while jcode is still connecting (a fresh start can take longer than the connect wait) was
  # answered "not applied" and dropped. A session that is not connected yet is detected up front, so the
  # login check does not run against it; the switch is queued and sent when the connection is up.
  @doc false
  def connecting?(m, sid, row) do
    case m.call(sid, %{req: "get_runtime_info"}, 500) do
      {:error, {:not_connected, s}} -> s in [:connecting, :errored]
      # no session process yet: a fresh start writes its row before the process registers
      {:error, {:unavailable, _}} -> is_map(row) and row["status"] == "starting"
      _ -> false
    end
  end

  @doc false
  def connecting_switch(server, m, sid, r, ctx) do
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      # queued: the pick goes on the row now (the launch restore reads it), jcode's answer settles it below
      Router.call(server, {:sid, sid}, {:settle_switch, sid, r["type"], :queued, r}, Runtime.call_ms())
      deadline = System.monotonic_time(:millisecond) + Polianka.Config.get(:restore_model_wait_ms)
      # every request waits for the connection, not only the switch: the availability check reads the routes first
      req = fn body -> call_when_connected(m, sid, body, deadline, true) end
      res = Runtime.sync_rpc_result(r, req, ctx)
      # what jcode runs once the switch is answered (or refused): the row shows that, not the pick
      attrs = Models.read_back(m, sid)
      Router.call(server, {:sid, sid}, {:settle_switch, sid, r["type"], res, attrs}, Runtime.call_ms())
    end)

    %{"accepted" => true, "queued" => true, "connecting" => true, "applies" => "when the session connects"}
  end

  @doc false
  def switch_reply_ms, do: Polianka.Config.get(:switch_reply_ms)

  @doc false
  def rpc(st, s, r, cid \\ nil, actor \\ nil) do
    # a hub command with no agent actor is Lili's: the session server marks it "[Lili · time]"
    actor = if actor in [nil, "lili"] and is_binary(cid), do: "human", else: actor
    # the hub command id lands on the durable user event (the transcript shows the prompt once);
    # the actor ("human" when Lili sent it) feeds the human-only tool checks (hub_delegate, hub_session)
    imgs = if is_map(r) and is_list(r["images"]) and r["images"] != [], do: r["images"]
    rem = if is_map(r) and is_binary(r["reminder"]) and r["reminder"] != "", do: r["reminder"]
    # what she attached (sha, name, bytes, mime) goes to the durable user row: her bubble shows it
    atts = if is_map(r) and is_list(r["attachments"]) and r["attachments"] != [], do: r["attachments"]
    ctx = %{m: Runtime.mod(st), id: s["id"], cid: cid, actor: actor, imgs: imgs, rem: rem, atts: atts}
    results = for req <- Runtime.rpc_requests(r), do: rpc_one(req, ctx, st, s, r)
    # the first failure decides (Delivery retries :noproc/:errored/:timeout until the session is back)
    Enum.find(results, :ok, &match?({:error, _}, &1))
  end

  defp rpc_send(%{m: m, id: id, cid: cid, actor: actor, imgs: imgs, rem: rem} = ctx, msg) do
    cond do
      (is_binary(cid) or is_binary(actor) or imgs != nil or rem != nil) and function_exported?(m, :send_message, 3) ->
        m.send_message(id, msg, cmd_id: cid, actor: actor, images: imgs, reminder: rem, attachments: ctx[:atts])

      rem != nil ->
        m.send_message(id, rem <> "\n\n" <> msg)

      true ->
        m.send_message(id, msg)
    end
  end

  defp rpc_one({:send, msg}, ctx, _st, _s, _r) when is_binary(msg), do: rpc_send(ctx, msg)

  defp rpc_one({:follow_up, msg}, ctx, _st, _s, _r) when is_binary(msg), do: rpc_follow_up(ctx, msg)
  defp rpc_one({:steer, msg}, ctx, _st, _s, _r) when is_binary(msg), do: rpc_steer(ctx, msg)

  # a switch waits for the session's connection (a raw request sent while it connects was dropped)
  defp rpc_one({:request, body}, %{m: m, id: id}, st, s, r) do
    if switch?(body),
      do: rpc_switch(m, id, H.kind(body), body, st, s, r),
      else: m.request(id, body)
  end

  # Send now (TS sendNow): queued follow-ups go in urgently, the turn is never cancelled
  defp rpc_one(:send_now, %{m: m, id: id}, _st, _s, _r) do
    if function_exported?(m, :send_now, 1),
      do: m.send_now(id),
      else: Logger.warning("edge runtime: rpc #{id} send_now unsupported")
  end

  # a request the translation could not make (unknown type, no level) is an error of the command, not a skip
  defp rpc_one({:error, msg}, %{id: id}, _st, _s, _r) when is_binary(msg) do
    Logger.warning("edge runtime: rpc #{id} refused: #{msg}")
    {:error, msg}
  end

  defp rpc_one(other, %{id: id}, _st, _s, _r), do: Logger.warning("edge runtime: rpc #{id} skipped #{inspect(other)}")

  defp rpc_follow_up(%{m: m, id: id, cid: cid, actor: actor, imgs: imgs, rem: rem} = ctx, msg) do
    if function_exported?(m, :send_message, 3),
      do:
        m.send_message(id, msg,
          cmd_id: cid,
          actor: actor,
          images: imgs,
          reminder: rem,
          after_turn: true,
          attachments: ctx[:atts]
        ),
      else: rpc_send(ctx, msg)
  end

  defp rpc_steer(%{m: m, id: id, cid: cid, actor: actor, imgs: imgs} = ctx, msg) do
    cond do
      (is_binary(cid) or is_binary(actor) or imgs != nil) and function_exported?(m, :steer, 3) ->
        m.steer(id, msg, cmd_id: cid, actor: actor, images: imgs, reminder: ctx[:rem], attachments: ctx[:atts])

      function_exported?(m, :steer, 2) ->
        m.steer(id, msg)

      match?(%{status: :idle}, Answers.safe_info(m, id)) ->
        rpc_send(ctx, msg)

      true ->
        m.request(id, H.steer_text(msg, false))
    end
  end

  defp rpc_switch(m, id, kind, body, st, s, r) do
    res = request_when_connected(m, id, body, System.monotonic_time(:millisecond) + connect_wait_ms())

    if kind == :set_effort,
      do: Models.log_effort(st, s, H.setting(body), r["origin"] || "switch", Models.effort_outcome(res))

    Models.settle_switch(st, s, kind, res)
    res
  end

  # `go?` is asked before every attempt: false ends the wait with :superseded (the launch restore gives way to a pick)
  @doc false
  def request_when_connected(m, sid, body, deadline, go? \\ fn -> true end) do
    if go?.() do
      r =
        try do
          m.request(sid, body)
        catch
          k, e -> {:error, {k, e}}
        end

      case r do
        {:error, {:not_connected, _}} = e -> retry_request(m, sid, body, deadline, e, go?)
        {:error, {:exit, {:noproc, _}}} = e -> retry_request(m, sid, body, deadline, e, go?)
        r -> r
      end
    else
      :superseded
    end
  end

  @doc false
  def retry_request(m, sid, body, deadline, e, go? \\ fn -> true end) do
    if System.monotonic_time(:millisecond) >= deadline do
      e
    else
      Process.sleep(Polianka.Config.get(:restore_model_poll_ms))
      request_when_connected(m, sid, body, deadline, go?)
    end
  end
end
