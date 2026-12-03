defmodule Polianka.TopicLink.Banner do
  @moduledoc """
  The one-line banner a topic shows when its owner is a topic node: `offline since <time>` while no link is up,
  `replica N events behind` while linked but behind, nothing otherwise. A topic the live node owns never has one.
  Pure: it takes the owner row (`Catalog.get/2`) and the link view (`Hub.link/1`, nil or a map).
  """

  @doc "The banner text or nil."
  @spec text(map, map | nil) :: String.t() | nil
  def text(%{"owner" => "topic_node"}, %{up: true, behind: n}) when is_integer(n) and n > 0,
    do: "replica #{n} events behind"

  def text(%{"owner" => "topic_node"}, %{up: true}), do: nil
  def text(%{"owner" => "topic_node"}, %{since: since}), do: offline(since)
  def text(%{"owner" => "topic_node"}, _), do: "offline"
  def text(_, _), do: nil

  defp offline(since) when is_integer(since),
    do: "offline since " <> (since |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601())

  defp offline(_), do: "offline"
end
