defmodule Polianka.Core.ToolHandler.Dispatch do
  @moduledoc """
  Decides where an agent tool call runs: the global `Polianka.Core.ToolHandler` (flag
  `:tools_per_topic` off for the call's topic) or the `Polianka.Topic.Server` of that topic (on).

  The topic is the frame's `"topic"`, else the caller's `topic:` option, else the topic that owns the
  frame's session (`Polianka.Core.Indexes`). A call without a known topic stays on the global path,
  which answers it with `unknown topic` as it always did.

  `shadow/3` (config `:polianka, :tools_shadow, true`) builds a read-only tool a second time against the
  topic's own projection after the global handler answered, and counts a difference
  (`Counters.fallback(:tools_shadow_mismatch, tool)`), so the per-topic path can be checked on live
  data before the flag goes on.
  """
  alias Polianka.Core.Indexes
  alias Polianka.Core.ToolHandler.Tools
  require Logger

  @read_only ~w(hub_list hub_results hub_watches ledger_query hub_access)

  @doc "`{:topic, topic}` when the call runs in that topic's server, else `:global`."
  def route(frame, opts) when is_map(frame) do
    if Keyword.get(opts, :server, Polianka.Core.ToolHandler) == Polianka.Core.ToolHandler do
      case topic_of(frame, opts) do
        t when is_binary(t) -> if Polianka.Flags.on?(t, :tools_per_topic), do: {:topic, t}, else: :global
        _ -> :global
      end
    else
      :global
    end
  end

  def route(_, _), do: :global

  @doc false
  def topic_of(frame, opts), do: frame["topic"] || opts[:topic] || Indexes.session_topic(frame["session_id"])

  @doc "Send the frame to the topic's server. Exits like `GenServer.call/3` (the caller handles a timeout)."
  def call(topic, frame, timeout) do
    case Polianka.Topic.ensure_started(topic) do
      {:ok, pid} -> GenServer.call(pid, {:tool, frame, System.monotonic_time(:millisecond)}, timeout)
      _ -> Polianka.Tools.to_res_frame(frame["req_id"], {:error, "#{frame["tool"]}: unknown topic"})
    end
  end

  @doc "Compare a read-only tool's global reply with the same tool built on the topic's projection."
  def shadow(frame, opts, reply) do
    if shadow?(frame, reply) do
      topic = topic_of(frame, opts)
      if is_binary(topic), do: start(fn -> compare(frame, topic, reply) end)
    end

    :ok
  end

  defp start(fun) do
    case Process.whereis(Polianka.Tasks) && Task.Supervisor.start_child(Polianka.Tasks, fun) do
      {:ok, _} -> :ok
      _ -> spawn(fun)
    end
  end

  defp compare(frame, topic, reply) do
    with {:ok, proj} <- Polianka.Topic.projection_state(topic),
         {:ok, args} <- Polianka.Boundary.ToolArgs.parse_tool_args(frame["args"]) do
      ctx = Map.put(Tools.ctx(frame, topic, proj), :per_topic, true)

      case Tools.build(frame["tool"], args, ctx) do
        {:ok, _events, result} ->
          mine = Polianka.Tools.to_res_frame(frame["req_id"], {:ok, result})
          if Map.take(mine, ["text", "details"]) != Map.take(reply, ["text", "details"]) do
            Polianka.Counters.fallback(:tools_shadow_mismatch, frame["tool"])
            Logger.warning("tools shadow: #{frame["tool"]} in #{topic} differs between the global handler and the topic")
          end

        other ->
          Polianka.Counters.fallback(:tools_shadow_mismatch, frame["tool"])
          Logger.warning("tools shadow: #{frame["tool"]} in #{topic} not built on the topic: #{inspect(other, limit: 3)}")
      end
    end
  catch
    _, _ -> Polianka.Counters.fallback(:tools_shadow_mismatch, frame["tool"])
  end

  defp shadow?(frame, reply) do
    Application.get_env(:polianka, :tools_shadow, false) and is_map(frame) and frame["tool"] in @read_only and
      reply["ok"] == true
  end
end
