defmodule Polianka.EdgeLink.Hub do
  @moduledoc """
  Which server answers the core side of the edge calls (`EdgeLink.Core.command/5`, `owner/2`, `edges/1`,
  `blob_source(s)/2`, `fetch_blob/3`): `config :polianka, :test_edge_core` when set (tests), else `EdgeLink.Core`.
  """
  alias Polianka.EdgeLink.Core

  @doc "The server for `edge` (nil: any edge, e.g. a session owner lookup)."
  def core(_edge \\ nil), do: Polianka.Config.get(:test_edge_core) || Core

  @doc "`%{edge => %{up, since}}` of the edges this node can reach (the partition banner)."
  def edges, do: Core.edges(core())

  @doc "The home edge of `sid`, as the edge server knows it."
  def owner(sid), do: Core.owner(sid, core())
end
