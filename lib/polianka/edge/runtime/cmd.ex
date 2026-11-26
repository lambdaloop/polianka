defmodule Polianka.Edge.Runtime.Cmd do
  @moduledoc false
  # Timing and logging around one runtime command; the ops themselves live in Polianka.Edge.Commands.*.
  alias Polianka.Edge.Commands
  alias Polianka.Edge.Router
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Util
  import Polianka.Edge.Runtime.Mirror
  require Logger

  # a runtime call (or a caller's wait for one) slower than this is logged with its name and caller
  @slow_ms 1_000

  @doc false
  def call_cmd(server, cmd) do
    topic = Router.topic_for(Router.inst(server), cmd)
    inflight(mirror_for(server), cmd, :inc, topic)

    timed(cmd_label(cmd), cmd_caller(cmd), fn ->
      Router.call(server, {:topic, topic}, {:cmd, cmd}, Runtime.call_ms())
    end)
  end

  @doc false
  def cmd_label(c) when is_map(c) do
    r = c["rpc"] || c["args"] || c
    t = if is_map(r), do: r["type"]
    if t, do: "#{c["op"]}/#{t}", else: "#{c["op"]}"
  rescue
    _ -> "cmd"
  end

  def cmd_label(_), do: "cmd"

  @doc false
  def cmd_caller(c) when is_map(c), do: "via #{inspect(c["via"])} actor #{inspect(c["actor"])}"
  def cmd_caller(_), do: "?"

  # a runtime call (or a caller's wait for one) slower than @slow_ms is logged with its name and caller
  @doc false
  def timed(label, caller, fun) do
    t0 = System.monotonic_time(:millisecond)

    try do
      fun.()
    after
      ms = System.monotonic_time(:millisecond) - t0
      if ms > @slow_ms, do: Logger.warning("edge runtime slow call: #{label} took #{ms} ms (caller #{caller})")
    end
  end

  @doc false
  def apply_guarded(cmd, st) do
    Commands.run(cmd["op"], cmd, st)
  rescue
    e -> {Util.err(Exception.message(e)), st}
  end
end
