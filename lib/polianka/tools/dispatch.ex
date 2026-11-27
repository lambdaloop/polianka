defmodule Polianka.Tools.Dispatch do
  @moduledoc """
  Core side of the Polianka agent tools: turns a `ToolReqFrame` (forwarded by the edge outbox or a
  `:core` round trip, see `Polianka.Tools`) into events and a `ToolResFrame`, by handing it to the
  `Polianka.Topic.Server` of the frame's topic (which runs `Polianka.Topic.Tools` over the topic's own
  projection and appends the events itself).

      Polianka.Tools.Dispatch.handle(%{"t" => "tool_req", "req_id" => ulid, "topic" => topic,
        "tool" => "hub_post", "args" => %{...}, "session_id" => sid, "cwd" => nil})
      #=> %{"t" => "tool_res", "req_id" => ulid, "ok" => true, "text" => ..., "details" => ...}

  Idempotency: every id (event ids, post/result/ask/... ids) and every timestamp is derived from
  `req_id` (timestamps from its ULID time), so a retried frame produces byte-identical events. The
  store dedupes on event id, the projection skips event ids it has already applied, and the reply is
  cached by req_id in the topic's tool state, so a retry returns exactly the first reply.

  The topic is the frame's `"topic"`, else the caller's `topic:` option, else the topic that owns the
  frame's session (`Polianka.Core.Indexes`). A call without a known topic is answered with
  `unknown topic`.

  Options of `handle/2`: `:edge` (the link the frame arrived on; sets the frame's `"edge"`, which
  becomes `ctx.edge` and the default hub_spawn host), `:topic` (for frames without `"topic"`) and
  `:timeout` (ms, default 15 s, longer for an explicit resume).
  """
  alias Polianka.Core.Indexes
  alias Polianka.Tools.Hub
  require Logger

  @doc "Handle one tool_req frame. Returns a ToolResFrame map."
  def handle(frame, opts \\ []) do
    # `edge:` is the link identity the frame arrived on; it beats whatever the frame claims
    frame = if is_map(frame) and is_binary(opts[:edge]), do: Map.put(frame, "edge", opts[:edge]), else: frame
    timeout = opts[:timeout] || call_timeout(frame)

    try do
      case topic_of(frame, opts) do
        t when is_binary(t) -> call(t, frame, timeout)
        _ -> unknown_topic(frame)
      end
    catch
      # a tool that outlives its deadline is an error the caller can retry (same req_id), not a crash
      :exit, {:timeout, _} ->
        Polianka.Counters.fallback(:tool_timeout, is_map(frame) && frame["tool"])
        Logger.warning("tools: #{inspect(is_map(frame) && frame["tool"])} timed out after #{timeout} ms")
        req = if is_map(frame), do: frame["req_id"]
        req |> Polianka.Tools.to_res_frame({:error, "tool timed out after #{timeout} ms"}) |> Map.put("retry", true)

      # the topic server died or stopped mid call (idle stop, crash, restart): the same error to retry, not an exit
      # in the caller (the edge link core, a `:core` round trip or the core-only outbox task)
      :exit, reason ->
        Polianka.Counters.fallback(:tool_topic_down, is_map(frame) && frame["tool"])

        Logger.warning(
          "tools: #{inspect(is_map(frame) && frame["tool"])} topic server down: #{inspect(reason, limit: 5)}"
        )

        req = if is_map(frame), do: frame["req_id"]
        req |> Polianka.Tools.to_res_frame({:error, "topic server went away, retry"}) |> Map.put("retry", true)
    end
  end

  # an explicit resume waits for the host's first start (Hub.resume_ack_ms) after the topic replies
  defp call_timeout(%{"tool" => t}) when t in ["hub_send", "hub_session"], do: Hub.resume_ack_ms() + 15_000
  defp call_timeout(_), do: 15_000

  @doc false
  def topic_of(frame, opts) when is_map(frame),
    do: frame["topic"] || opts[:topic] || Indexes.session_topic(frame["session_id"])

  def topic_of(_, opts), do: opts[:topic]

  @doc "Send the frame to the topic's server. Exits like `GenServer.call/3` (`handle/2` catches the exit)."
  def call(topic, frame, timeout) do
    case Polianka.Topic.ensure_started(topic) do
      {:ok, pid} -> GenServer.call(pid, {:tool, frame, System.monotonic_time(:millisecond)}, timeout)
      _ -> unknown_topic(frame)
    end
  end

  defp unknown_topic(frame) do
    {req, tool} = if is_map(frame), do: {frame["req_id"], frame["tool"]}, else: {nil, nil}
    Polianka.Tools.to_res_frame(req, {:error, "#{tool}: unknown topic"})
  end
end
