defmodule Polianka.Tools.Hub.AccessRepair do
  @moduledoc """
  `hub_access_request` with `repair: true`: the session's own declared grant did not reach its
  sandbox (a write fails although `hub_access` lists it, or an allow left nothing listed). It
  re-sends the record the session already has to its host (restart at the next turn boundary): no
  card, nothing widened, nothing added.
  """
  alias Polianka.Access.Judge
  require Logger
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @doc false
  def run(ctx, me, acc) do
    cmd = %{
      "op" => "set_access",
      "internal" => true,
      "actor" => "repair",
      "via" => "hub_access_request",
      "args" => %{"node" => ctx.session, "access" => acc}
    }

    line = Polianka.Access.line(Judge.running(me, acc))

    case edge_cmd(ctx, ctx.session, "repair:" <> ctx.key, cmd) do
      {:ok, how} ->
        Logger.info("access repair for #{me["name"] || ctx.session}: #{line} (#{how})")

        ok(
          [],
          "Access repair sent: your recorded access (#{line}) is being applied again, no card and nothing new granted. Your session restarts with it at a tool-call boundary or when your turn ends. Continue other work. If it still fails after the restart, contact_parent blocked with the exact path, the error and the time.",
          %{"repair" => true, "access" => acc, "pending_restart" => true}
        )

      {:error, e} ->
        {:error, "hub_access_request: repair could not be sent: #{e}"}
    end
  end
end
