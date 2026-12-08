defmodule Polianka.Edge.Runtime.SyncRpc do
  @moduledoc """
  Synchronous rpc reply shaping for session commands
  """
  alias Polianka.Harness.H
  import Polianka.Edge.Runtime.Util

  alias Polianka.Jcode.Effort
  alias Polianka.Tools.Models, as: ToolModels

  @doc false
  def sync_rpc_result(r, req, ctx \\ %{})

  # TS get_state / get_session_stats / get_messages, from the session's info and jcode history
  def sync_rpc_result(%{"type" => "get_state"}, _req, ctx), do: state_reply(ctx)
  def sync_rpc_result(%{"type" => "get_session_stats"}, _req, ctx), do: stats_reply(ctx)
  def sync_rpc_result(%{"type" => "get_messages"}, req, _ctx), do: messages_reply(req)

  def sync_rpc_result(r, req, ctx), do: sync_more(r, req, ctx)

  defp state_reply(ctx) do
    i = info_of(ctx)

    ok(%{
      "model" => i[:model],
      "provider" => i[:provider],
      "thinkingLevel" => i[:thinking] || i[:effort],
      "isStreaming" => i[:status] == :working,
      "status" => i[:status] && to_string(i[:status]),
      "sessionId" => ctx[:sid] || i[:id],
      "pendingMessageCount" =>
        case i[:follow_ups] do
          n when is_integer(n) -> n
          l -> length(List.wrap(l))
        end,
      "messageCount" => i[:turns] || 0
    })
  end

  defp stats_reply(ctx) do
    i = info_of(ctx)

    ok(%{
      "cost" => i[:cost],
      "contextUsage" => i[:context] || i[:context_usage],
      "compactions" => i[:compactions] || 0,
      "turns" => i[:turns] || 0
    })
  end

  defp messages_reply(req) do
    case req.(H.history()) do
      {:ok, %{"messages" => ms}} -> ok(%{"messages" => ms})
      {:ok, ms} when is_list(ms) -> ok(%{"messages" => ms})
      {:ok, other} -> ok(%{"messages" => List.wrap(other["history"] || other[:messages] || [])})
      {:error, e} -> err("get_messages: #{inspect(e)}")
    end
  end

  # clear_queue: the queued follow-ups (session server) and jcode's pending soft interrupts
  defp sync_more(%{"type" => "clear_queue"}, req, ctx) do
    clear = ctx[:clear] || fn -> {:error, :unsupported} end

    cleared =
      case clear.() do
        {:ok, n} -> n
        n when is_integer(n) -> n
        _ -> nil
      end

    req.(H.cancel_all_queued())
    if cleared == nil, do: ok(%{"cleared" => nil, "follow_ups" => "unsupported"}), else: ok(%{"cleared" => cleared})
  end

  # a catalog jcode did not list (or listed with no usable login) is a refusal with its reason, not an empty picker
  defp sync_more(%{"type" => "get_available_models"} = r, req, _ctx) do
    case H.live(req, refresh: r["refresh"] == true, wait_ms: Polianka.Config.get(:catalog_refresh_ms)) do
      {:error, why} -> err(if(is_binary(why), do: why, else: inspect(why)))
      rows -> ok(%{"models" => rows})
    end
  end

  defp sync_more(%{"type" => "set_thinking_level"} = r, req, ctx) do
    case level_of(r) do
      nil ->
        err("set_thinking_level: no level")

      level ->
        case pick_refusal(level, (ctx[:stored] || %{})["model"]) do
          nil -> req_thinking(req, level, %{}, ctx, "pick")
          why -> err(why)
        end
    end
  end

  defp sync_more(%{"type" => "set_model"} = r, req, ctx) do
    case r |> model_of() |> resolve_short(req) do
      {:error, why} -> err(why)
      {:ok, {provider, id}} -> set_model_on(provider, id, r, req, ctx)
    end
  end

  @doc false
  def set_model_on(provider, id, r, req, ctx) do
    spec = "#{provider}/#{id}"

    cond do
      id in [nil, ""] ->
        err("set_model: no model")

      why = H.unavailable_after_auth_refresh(req, provider, id, wait_ms: auth_wait()) ->
        err(why)

      why = pick_refusal(level_of(r), spec) ->
        err(why)

      true ->
        base = %{"model" => spec}

        case req.(H.set_model(H.model_spec(provider, id))) do
          {:error, :timeout} ->
            after_model(Map.merge(base, %{"applies" => "next_request", "queued" => true}), r, req, ctx)

          {:error, e} ->
            err("#{spec} not applied: #{H.refusal(e)}") |> Map.put("refused", H.refusal(e))

          {:ok, _} ->
            after_model(base, r, req, ctx)
        end
    end
  end

  @doc false
  def info_of(ctx),
    do:
      (case ctx[:info] && ctx[:info].() do
         %{} = i -> i
         _ -> %{}
       end)

  # a model switch always sends an effort: the picked level, else the session's stored level for the new model
  @doc false
  def after_model(base, r, req, ctx) do
    case {level_of(r), (ctx[:stored] || %{})["thinking"]} do
      {nil, stored} ->
        # no pick: re-send the stored level only when it is valid for the new model, else jcode keeps its own
        if stored && Effort.check(stored, base["model"]) == :ok,
          do: req_thinking(req, stored, base, ctx, "model_switch", base["model"]),
          else: base

      {l, _} ->
        req_thinking(req, l, base, ctx, "pick", base["model"])
    end
  end

  @doc false
  def req_thinking(req, level, base, _ctx, _origin, _model \\ nil) do
    # a pick writes nothing: the stored row follows the settings jcode reports it runs (settings events)
    thinking_result(H.apply_thinking(req, level), base)
  end

  # the reason a picked level is refused for a model (off is not available where thinking is always on)
  @doc false
  def pick_refusal(nil, _model), do: nil

  def pick_refusal(level, model) do
    cond do
      level not in Effort.levels() -> "thinking not applied: #{level} is not a thinking level"
      level == "off" and Effort.always_on?(model) -> "thinking not applied: off is not available on #{model}"
      true -> nil
    end
  end

  @doc false
  def thinking_result({:ok, l}, base), do: ok(Map.put(base, "level", l))

  def thinking_result({:queued, l}, base),
    do: ok(Map.merge(base, %{"level" => l, "applies" => "next_request", "queued" => true}))

  def thinking_result({:error, e}, base),
    do: base |> Map.merge(err("thinking not applied: #{e}")) |> Map.put("refused", e)

  @doc false
  def level_of(r),
    do:
      (case r["level"] || r["thinking"] do
         l when is_binary(l) and l != "" -> l
         _ -> nil
       end)

  # provider/modelId, or model as "provider/id", "provider:id" or a bare id
  @doc false
  def model_of(%{"modelId" => id} = r) when is_binary(id) and id != "",
    do: {H.provider_key(r["provider"] || H.provider_of_model(id)), id}

  def model_of(%{"model" => m}) when is_binary(m) and m != "" do
    case Regex.run(~r{^([^/:]+)[/:](.+)$}, m) do
      [_, p, id] -> {H.provider_key(p), id}
      _ -> {H.provider_of_model(m), m}
    end
  end

  def model_of(_), do: {nil, nil}

  # A short name ("sonnet", "opus") or an id is checked against the session's live catalog before it is
  # sent: a name jcode does not list is an error that names it and lists the valid ones (before, it went
  # on to jcode, which refused it at connect time, or passed silently when the list was empty).
  defp auth_wait, do: Polianka.Config.get(:auth_refresh_ms)

  @doc false
  def resolve_short({"jcode", id}, req) when is_binary(id) and id != "" do
    rows =
      case H.live(req) do
        {:error, _why} -> []
        rows -> rows
      end

    case ToolModels.resolve(id, rows) do
      {:ok, %{"provider" => p, "id" => i}, _} -> {:ok, {H.provider_key(p), i}}
      {:error, _} -> {:error, ToolModels.unknown_model(id, rows)}
    end
  end

  # a provider-qualified model (anthropic/..., openai/...) is sent as it is: jcode's own checks report it
  def resolve_short(pair, _req), do: {:ok, pair}

  @doc false
  # moved unchanged from the runtime
  def rpc_requests(r) do
    level =
      case r["level"] || r["thinking"] do
        "minimal" -> "low"
        l when is_binary(l) -> H.effort(l)
        l -> l
      end

    rpc_for_type(r["type"], r, level)
  end

  # a web send (prompt + streamingBehavior steer) steers a running turn; idle, Session.Server makes it a send
  defp rpc_for_type("prompt", %{"streamingBehavior" => "steer"} = r, _level), do: [{:steer, r["message"]}]
  defp rpc_for_type(t, r, _level) when t in ["prompt", nil], do: [{:send, r["message"]}]

  # After turn: waits for the running turn to end (the session server holds it)
  defp rpc_for_type("follow_up", r, _level), do: [{:follow_up, r["message"]}]
  defp rpc_for_type("steer", r, _level), do: [{:steer, r["message"]}]
  defp rpc_for_type("compact", _r, _level), do: [{:request, H.compact()}]

  defp rpc_for_type("abort", r, _level) do
    if(r["send_now"] == true,
      do: [:send_now],
      else: [{:request, H.abort(r["stopped_by"])}]
    )
  end

  defp rpc_for_type("set_thinking_level", _r, level) do
    if(level,
      do: [{:request, H.set_effort(level)}],
      else: [{:error, "set_thinking_level: no level"}]
    )
  end

  defp rpc_for_type("set_model", r, level) do
    model = if(is_binary(r["modelId"]), do: H.model_spec(r["provider"], r["modelId"]), else: r["model"])

    [{:request, H.set_model(model)}] ++
      if(level, do: [{:request, H.set_effort(level)}], else: [])
  end

  defp rpc_for_type("get_available_models", _r, _level),
    do: [{:error, "get_available_models needs a session that answers requests"}]

  defp rpc_for_type(t, _r, _level), do: [{:error, "unknown rpc type #{inspect(t)}"}]
end
