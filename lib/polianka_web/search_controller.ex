defmodule PoliankaWeb.SearchController do
  @moduledoc "GET /api/search?q=&kinds=a,b&topic=&node=&author=&include_inactive=1&limit=&offset= (port of the hub's /api/search)."
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn

  def index(conn, params) do
    opts = [
      kinds: (params["kinds"] || "") |> String.split(",", trim: true),
      topic: blank(params["topic"]),
      node: blank(params["node"]),
      author: blank(params["author"]),
      include_inactive: params["include_inactive"] in ["1", "true"],
      limit: params["limit"] || "20",
      offset: params["offset"] || "0",
      timeout: 5_000
    ]

    case Polianka.Search.search(params["q"] || "", opts) do
      {:ok, res} ->
        json(conn, %{hits: res.hits, total: res.total, query: query_json(res.query)})

      {:error, why} ->
        conn |> put_status(503) |> json(%{error: to_string(why)})
    end
  end

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  defp query_json(q) do
    q
    |> Map.update!(:terms, fn ts -> Enum.map(ts, fn {k, t} -> [k, t] end) end)
    |> Map.update!(:neg, fn ts -> Enum.map(ts, fn {k, t} -> [k, t] end) end)
  end
end
