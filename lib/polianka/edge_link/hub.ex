defmodule Polianka.EdgeLink.Hub do
  @moduledoc """
  Which server answers the core side of the edge calls (`EdgeLink.Core.command/5`, `owner/2`, `edges/1`,
  `blob_source(s)/2`, `fetch_blob/3`): `config :polianka, :test_edge_core` when set (tests), `EdgeLink.Core` while
  it runs (remote edges), else `EdgeLink.Local` (the in-node edge, step 21). `core/1` with an edge id picks
  `Local` for the node's own edge even when `Core` runs for remote ones.
  """
  alias Polianka.EdgeLink.{Core, Local}

  @doc "The server for `edge` (nil: any edge, e.g. a session owner lookup)."
  def core(edge \\ nil) do
    cond do
      mod = Polianka.Config.get(:test_edge_core) -> mod
      local?() and (edge == local_edge() or Process.whereis(Core) == nil) -> Local
      true -> Core
    end
  end

  @doc "`%{edge => %{up, since}}` of the edges this node can reach (the partition banner)."
  def edges do
    case {local?(), Process.whereis(Core)} do
      {true, nil} -> Core.edges(Local)
      {true, _} -> Map.merge(Core.edges(Core), Core.edges(Local))
      _ -> Core.edges(core())
    end
  end

  defp local?, do: Polianka.Config.get(:test_edge_core) == nil and Process.whereis(Local) != nil
  defp local_edge, do: Polianka.Jcode.Daemon.edge_id()
end
