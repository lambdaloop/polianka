defmodule Polianka.TopicLink.Health do
  @moduledoc """
  The topic links in `/health`: how many nodes are linked, which topics the hub refused events of (the node parks
  its link on that refusal and says nothing else, so this is where it shows) and which copies the hub repaired.
  Reads `Hub.links/1`; answers an empty report when the link is off or the hub is not running.
  """
  alias Polianka.TopicLink.Hub

  @doc "`%{up, down, refused: [%{topic, reason, text, at}], healed: [%{topic, from_seq, moved, at}]}`."
  def report(hub \\ Hub) do
    links = links(hub)

    %{
      up: Enum.count(links, fn {_t, v} -> v.up end),
      down: Enum.count(links, fn {_t, v} -> not v.up end),
      refused: for({t, %{refused: %{} = r}} <- links, do: Map.put(r, :topic, t)),
      healed: for({t, %{healed: %{} = h}} <- links, do: Map.put(h, :topic, t))
    }
  end

  @doc "One warning per topic whose events the hub refuses (its node link is parked until the refusal is resolved)."
  def warnings(hub \\ Hub) do
    for r <- report(hub).refused,
        do: %{topic: r.topic, warning: "topic link parked: the hub refused the node's events: #{r.text}"}
  end

  @doc """
  What the topic page says about the link of `topic`: `{:parked, text}` while the hub refuses the node's events,
  `{:healed, text}` once it repaired a diverged copy, `nil` otherwise (or when the link is off).
  """
  def note(topic, hub \\ Hub) do
    case links(hub)[topic] do
      %{refused: %{text: text}} ->
        {:parked, "Topic link parked: the hub refused the node's events (#{text}). The node retries on its own."}

      %{healed: %{from_seq: seq, moved: n}} ->
        {:healed,
         "Topic link repaired: the hub copy diverged at seq #{seq}, #{n} hub-written events were moved back to the node."}

      _ ->
        nil
    end
  end

  defp links(hub) do
    Hub.links(hub)
  catch
    :exit, _ -> %{}
  end
end
