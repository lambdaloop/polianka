defmodule PoliankaWeb.Actions.BrokerRemote do
  @moduledoc "Sends a broker answer to the edge that owns the session, as an EdgeLink command (idem `broker:<ask>`)."
  alias Polianka.Commands
  alias Polianka.EdgeLink.{Core, Hub}

  def answer(ask, aid, args, approver, opts) do
    sid = ask["session"] || ask["node"]
    edge = opts[:edge] || ask["edge"] || safe(fn -> Core.owner(sid, opts[:edge_core] || Hub.core()) end)
    core = opts[:edge_core] || Hub.core(edge)

    if is_binary(edge) do
      c = %{"op" => "broker_answer", "ask" => aid, "option" => args["option"], "approver" => approver, "session" => sid}
      safe(fn -> Commands.Edge.enqueue(edge, "broker:" <> aid, c, opts[:ttl_ms] || 24 * 3600 * 1000, core) end)
    else
      {:error, :no_edge}
    end
  end

  defp safe(f) do
    f.()
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:exit, r}}
  end
end
