defmodule PoliankaWeb.TopicTouch do
  @moduledoc """
  When Lili last did something in a topic: sent a message, answered a card (Start on a start card too)
  or opened one of its pages. Only her actions on the web touch a topic; agent turns, wakes and tool calls
  never do. The sidebar lists topics by this time, newest first.

  One small map `tid => unix seconds` in an ETS table (read on every sidebar draw, no table scan),
  saved as one JSON document in the event store's meta under `topic:touched`. A save happens in the
  background when a topic's time moved by at least 30 seconds since its last save, so a burst of
  clicks writes once; a restart loses at most that much.
  """

  require Logger

  @tab :polianka_topic_touch
  @key "topic:touched"
  @save_s 30
  @max 500

  @doc "Lili acted in topic `tid` now (or at `at`, unix seconds)."
  @spec touch(String.t() | nil, integer | nil) :: :ok
  def touch(tid, at \\ nil)

  def touch(tid, at) when is_binary(tid) and tid != "" do
    at = at || System.system_time(:second)
    all = all()
    :ets.insert(tab(), {:at, Map.put(all, tid, max(at, Map.get(all, tid, 0)))})
    maybe_save(tid, at)
    :ok
  end

  def touch(_, _), do: :ok

  @doc "Lili acted on session `nid`: touches its topic (resolving the topic may read the store; call off a page process)."
  @spec touch_node(String.t() | nil) :: :ok
  def touch_node(nid) when is_binary(nid) do
    case PoliankaWeb.Read.topic_of(nid) do
      {:ok, tid} -> touch(tid)
      _ -> :ok
    end
  rescue
    e -> warn("topic of #{nid}", e)
  catch
    :exit, e -> warn("topic of #{nid}", e)
  end

  def touch_node(_), do: :ok

  @doc "Every touched topic: `%{tid => unix seconds}`."
  @spec all() :: %{String.t() => integer}
  def all do
    case :ets.lookup(tab(), :at) do
      [{:at, m}] -> m
      [] -> load()
    end
  end

  @doc "Topics (maps with `:id` and `:newest`) newest-touched first; never-touched ones after, by newest session."
  @spec sort([map]) :: [map]
  def sort(topics) when is_list(topics) do
    at = all()
    Enum.sort_by(topics, fn t -> {Map.get(at, t[:id], 0), t[:newest] || ""} end, :desc)
  end

  @doc """
  Topics in the order Lili last acted in them (`PoliankaWeb.TopicTouch`), newest first. While the browser holds
  the order (`order`: the ids the page shows) known topics keep their rows and a topic new to the page goes at
  the end, so nothing moves under her pointer; with `nil` it sorts.
  """
  def order(side, order) when is_list(order) do
    rank = order |> Enum.with_index() |> Map.new()
    {known, new} = Enum.split_with(side, &Map.has_key?(rank, &1[:id]))
    Enum.sort_by(known, &rank[&1[:id]]) ++ sort(new)
  end

  def order(side, _), do: sort(side)

  @doc false
  def reset do
    if :ets.whereis(@tab) != :undefined, do: :ets.delete_all_objects(@tab)
    :ok
  end

  defp load do
    m =
      case meta_get() do
        {:ok, json} when is_binary(json) -> decode(json)
        _ -> %{}
      end

    :ets.insert_new(tab(), {:at, m})
    [{:at, m}] = :ets.lookup(tab(), :at)
    m
  end

  @doc false
  def decode(json) do
    case JSON.decode(json) do
      {:ok, %{} = m} -> for {k, v} <- m, is_binary(k) and is_integer(v), into: %{}, do: {k, v}
      _ -> %{}
    end
  end

  defp maybe_save(tid, at) do
    saved = :ets.lookup(tab(), {:saved, tid})

    if saved == [] or at - elem(hd(saved), 1) >= @save_s do
      :ets.insert(tab(), {{:saved, tid}, at})
      doc = all() |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(@max) |> Map.new() |> JSON.encode!()
      Polianka.Bg.start("topic_touch", fn -> meta_put(doc) end)
    end
  end

  defp meta_get do
    Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), @key)
  rescue
    e -> warn("read", e, :error)
  catch
    :exit, e -> warn("read", e, :error)
  end

  defp meta_put(doc) do
    Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), @key, doc)
  rescue
    e -> warn("save", e)
  catch
    :exit, e -> warn("save", e)
  end

  defp warn(what, e, ret \\ :ok) do
    Logger.warning("topic touch: #{what} failed: #{inspect(e)}")
    ret
  end

  # owned by a supervised Agent under Polianka.Aux (as PoliankaWeb.Unread): it outlives the caller
  defp tab do
    if :ets.whereis(@tab) == :undefined do
      spec = %{
        id: __MODULE__.TableOwner,
        start: {Agent, :start_link, [fn -> :ets.new(@tab, [:named_table, :public, :set, read_concurrency: true]) end]}
      }

      Supervisor.start_child(Polianka.Aux, spec)
    end

    @tab
  end
end
