defmodule Polianka.TopicLink.Owner do
  @moduledoc """
  Where a topic lives, and the one routing input for everything the hub sends to a topic.

  `lookup/2` answers `%{kind: :live | :topic_node, link: :local | :up | :down, home, window_epoch, since, behind}`.
  While the flag `topic_link_enabled` is off every topic is `live` and nothing is read. `route/2` turns that into a
  target: `{:live, core}` (the edge link, as before), `{:topic_node, hub}` or `{:error, text}`. A topic node that
  cannot be reached is an error that says where the topic lives and since when: there is no fallback to another
  owner (R5, R6). `moved/3` finds a topic a node owns by its slug and folder, for the old live node to refuse (W11).

  Not `Polianka.Topic.Owner`: that is the node-local predicate ("may this node start or write the topic").
  """
  alias Polianka.EdgeLink.Hub, as: EdgeHub
  alias Polianka.Topic.Owner, as: TopicOwner
  alias Polianka.TopicLink.{Catalog, HomeRec, Hub}

  @pjcode_version 2

  @doc "The pjcode version that understands a moved topic; an older one is told to update."
  def pjcode_version, do: @pjcode_version

  @doc "Is the topic link on (flag `topic_link_enabled`, or `opts[:enabled]` in tests)?"
  def enabled?(opts \\ []), do: Keyword.get(opts, :enabled, Polianka.Config.get(:topic_link_enabled)) == true

  @doc "The owner of `topic` and the state of its link. Flag off: live, without any read."
  def lookup(topic, opts \\ []) do
    opts = merged(opts)
    if enabled?(opts), do: lookup_row(topic, Catalog.get!(store(opts), topic), opts), else: live()
  end

  # the seam `test_topic_link_owner` ([enabled:, store:, hub:]) seeds the options in tests; a call's own win
  defp merged(opts), do: Keyword.merge(Polianka.Config.get(:test_topic_link_owner) || [], opts)

  defp lookup_row(topic, %{"owner" => "topic_node"} = row, opts) do
    view = link(Keyword.get(opts, :hub, Hub), topic)

    %{
      kind: :topic_node,
      link: if(match?(%{up: true}, view), do: :up, else: :down),
      home: HomeRec.home(store(opts), topic) || row["home"],
      window_epoch: row["window_epoch"],
      since: view && view.since,
      behind: view && view.behind
    }
  end

  defp lookup_row(_topic, _row, _opts), do: live()

  defp live, do: %{kind: :live, link: :local, home: nil, window_epoch: 0, since: nil, behind: nil}

  @doc "`{:live, core}` | `{:topic_node, hub}` | `{:error, text}`; the edge for a live topic is `opts[:edge]`."
  def route(topic, opts \\ []) do
    opts = merged(opts)

    case lookup(topic, opts) do
      %{kind: :live} -> live_route(topic, opts)
      %{kind: :topic_node, link: :up} -> {:topic_node, Keyword.get(opts, :hub, Hub)}
      %{kind: :topic_node} = o -> {:error, down_text(topic, o)}
    end
  rescue
    e -> {:error, "topic #{topic}: owner lookup failed: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "topic #{topic}: owner lookup failed: #{inspect(r, limit: 5)}"}
  end

  defp live_route(topic, opts) do
    case TopicOwner.window() do
      nil -> {:live, EdgeHub.core(opts[:edge])}
      _ -> {:error, "topic #{topic}: " <> TopicOwner.not_local_text()}
    end
  end

  @doc "Why a topic node cannot be reached, and where the topic lives."
  def down_text(topic, %{home: home, since: since}) do
    "topic #{topic} lives on #{home || "its node"}; its node is " <> offline(since)
  end

  defp offline(since) when is_integer(since),
    do: "offline since " <> (since |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601())

  defp offline(_), do: "offline"

  @doc """
  The topic a node owns for `slug` in `cwd` (either may be nil): `{:ok, row}`, `{:several, rows}` when more than one
  matches (topics may share a folder: the caller asks which, it never guesses one nor creates another), or `:none`.
  """
  def moved(slug, cwd, opts \\ []) do
    opts = merged(opts)
    if enabled?(opts), do: find_moved(Catalog.all!(store(opts)), slug, cwd), else: :none
  end

  @doc """
  The owner row of `topic` (with `"topic"`) when a node owns it, else `:none`. The live node keeps the session rows of
  a moved topic (paused by the window), so a manager found by folder must still be checked here.
  """
  def moved_topic(topic, opts \\ []) do
    opts = merged(opts)

    with true <- is_binary(topic) and enabled?(opts),
         %{"owner" => "topic_node"} = row <- Catalog.get!(store(opts), topic) do
      {:ok, Map.put(row, "topic", topic)}
    else
      _ -> :none
    end
  end

  defp find_moved(rows, slug, cwd) do
    hits =
      for {topic, %{"owner" => "topic_node"} = r} <- rows,
          slug in [nil, r["slug"]],
          cwd in [nil, r["cwd"]],
          do: Map.put(r, "topic", topic)

    case hits do
      [row] -> {:ok, row}
      [] -> :none
      rows -> {:several, Enum.sort_by(rows, & &1["slug"])}
    end
  end

  @doc "What an old pjcode is told about a moved topic (W11)."
  def moved_text(%{"home" => home}), do: "topic moved to #{home}, rerun pjcode (version #{@pjcode_version})"

  defp link(hub, topic) do
    Hub.link(hub, topic)
  catch
    :exit, _ -> nil
  end

  defp store(opts), do: Keyword.get(opts, :store, Polianka.EventStore)
end
