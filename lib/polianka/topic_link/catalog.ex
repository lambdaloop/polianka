defmodule Polianka.TopicLink.Catalog do
  @moduledoc """
  Who owns a topic, one entity per topic: kind `topic_owner`, id = topic, all under the entity topic
  `hub:owners` (so a topic export, which copies a topic's own entities, never carries them).

  Data: `%{"owner" => "live" | "topic_node", "home", "window_epoch", "node_epoch", "head_seq", "moved_at"}`.
  No row means `owner = live`, so nothing changes until the migration writes rows.

  `decide/3` is the whole rule for what a topic node's `hello` means (S3), `reconcile/4` applies its verdict.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader

  @kind "topic_owner"
  @bucket "hub:owners"
  @window_kind "migration_window"
  @states ~w(idle preflight frozen closing draining exporting flipped smoke done rolling_back rolled_back aborted)
  @live %{"owner" => "live", "window_epoch" => 0}

  @doc "The owner row of `topic` (the default live row when none was written)."
  @spec get(term, String.t()) :: map
  def get(store, topic) do
    case Reader.entity_get(store, @kind, topic) do
      %{} = row -> row
      _ -> @live
    end
  end

  @doc "Like `get/2` but a store that fails raises: routing must never read a broken store as `live` (R6)."
  def get!(store, topic) do
    case Reader.entity_get(store, @kind, topic) do
      %{} = row -> row
      nil -> @live
      e -> raise "owner catalog unreadable: #{inspect(e, limit: 5)}"
    end
  end

  @doc "Like `all/1` but a store that fails raises."
  def all!(store) do
    case Reader.entities(store, @kind, @bucket) do
      rows when is_list(rows) -> Map.new(rows)
      e -> raise "owner catalog unreadable: #{inspect(e, limit: 5)}"
    end
  end

  @doc "The owner row of a topic that lives on a node: `slug` and `cwd` let the live node refuse an old pjcode."
  @spec moved_row(String.t(), non_neg_integer, String.t() | nil, String.t() | nil) :: map
  def moved_row(home, window_epoch, slug, cwd) do
    %{
      "owner" => "topic_node",
      "home" => home,
      "window_epoch" => window_epoch,
      "slug" => slug,
      "cwd" => cwd,
      "moved_at" => System.os_time(:millisecond)
    }
  end

  @doc "Write the owner row of `topic`."
  @spec put(term, String.t(), map) :: :ok | {:error, term}
  def put(store, topic, %{} = row) do
    res = EventStore.entity_put(store, @kind, topic, @bucket, row)
    Polianka.TopicLink.Forward.invalidate()

    case res do
      {:ok, _} -> :ok
      :ok -> :ok
      e -> {:error, e}
    end
  end

  @doc "The migration window states."
  def window_states, do: @states

  @doc "The migration window row (state, phase, epoch, since_ms, per-topic steps), or nil when there never was a window."
  @spec window_get(term) :: map | nil
  def window_get(store) do
    case Reader.entity_get(store, @window_kind, "window") do
      %{} = row -> row
      _ -> nil
    end
  end

  @doc "Write the window row: `state` must be one of `window_states/0`."
  @spec window_put(term, map) :: :ok | {:error, term}
  def window_put(store, %{"state" => s} = row) when s in @states do
    case EventStore.entity_put(store, @window_kind, "window", @bucket, row) do
      {:ok, _} -> :ok
      :ok -> :ok
      e -> {:error, e}
    end
  end

  @doc "Write many owner rows (`%{topic => row}`) plus, optionally, the window row in ONE store transaction."
  @spec put_many(term, %{String.t() => map}, map | nil) :: :ok | {:error, term}
  def put_many(store, rows, window \\ nil) do
    ents = for {t, r} <- rows, do: {@kind, t, @bucket, r}
    ents = if window, do: ents ++ [{@window_kind, "window", @bucket, window}], else: ents

    res = EventStore.entity_put_many(store, ents, 120_000)
    Polianka.TopicLink.Forward.invalidate()

    case res do
      :ok -> :ok
      {:ok, _} -> :ok
      e -> {:error, e}
    end
  end

  @doc "Every written owner row as `%{topic => row}`."
  @spec all(term) :: %{String.t() => map}
  def all(store) do
    case Reader.entities(store, @kind, @bucket) do
      rows when is_list(rows) -> Map.new(rows)
      _ -> %{}
    end
  end

  @doc """
  The verdict on a `hello` (a map with string keys) for a topic whose hub-side last seq is `last_seq`:
  `:accept`, `{:take, row}` (the topic side is the truth, write `row`) or `{:nack, reason, text}`.

  - owner `topic_node`: the same home is accepted (an older window epoch than the row's is `stale_owner`), any other
    home is `not_home`;
  - owner `live`: a smoke hello or a hello whose window epoch is not above the row's is `not_home`; a higher window
    epoch with a head seq at or above the hub's is a hub restored from before the window, the topic side wins; a
    lower head seq is the stale side, `stale_owner`.
  """
  @spec decide(map, map, non_neg_integer) :: :accept | {:take, map} | {:nack, String.t(), String.t()}
  def decide(%{"owner" => "topic_node"} = row, h, _last) do
    cond do
      row["home"] != h["home"] ->
        {:nack, "not_home", "this topic lives on #{row["home"]}"}

      (h["window_epoch"] || 0) < (row["window_epoch"] || 0) ->
        {:nack, "stale_owner", "this node is behind the migration window"}

      true ->
        :accept
    end
  end

  def decide(row, h, last) do
    cond do
      h["mode"] == "smoke" ->
        {:nack, "not_home", "this topic is served by the live node"}

      (h["window_epoch"] || 0) <= (row["window_epoch"] || 0) ->
        {:nack, "not_home", "this topic is served by the live node"}

      (h["head_seq"] || 0) >= last ->
        {:take, taken(h)}

      true ->
        {:nack, "stale_owner", "the hub has events this node does not"}
    end
  end

  defp taken(h) do
    %{
      "owner" => "topic_node",
      "home" => h["home"],
      "window_epoch" => h["window_epoch"],
      "node_epoch" => h["node_epoch"],
      "head_seq" => h["head_seq"],
      "moved_at" => System.os_time(:millisecond)
    }
  end

  # a topic created on a node: no owner row, nothing of it on the hub, a normal hello: the node side is the truth
  defp verdict(store, topic, hello, last_seq) do
    unseen? = last_seq == 0 and hello["mode"] != "smoke" and Reader.entity_get(store, @kind, topic) == nil

    if unseen?,
      do: {:take, moved_row(hello["home"], hello["window_epoch"] || 0, nil, nil)},
      else: decide(get(store, topic), hello, last_seq)
  end

  @doc "`decide/3` for the stored row, writing the row when the topic side wins. `:accept` or `{:nack, reason, text}`."
  @spec reconcile(term, String.t(), map, non_neg_integer) :: :accept | {:nack, String.t(), String.t()}
  def reconcile(store, topic, hello, last_seq) do
    case verdict(store, topic, hello, last_seq) do
      {:take, row} ->
        case put(store, topic, row) do
          :ok -> :accept
          {:error, _} -> {:nack, "unsupported", "the hub could not record the owner"}
        end

      verdict ->
        verdict
    end
  end
end
