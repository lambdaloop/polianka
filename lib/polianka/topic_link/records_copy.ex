defmodule Polianka.TopicLink.RecordsCopy do
  @moduledoc """
  The hub's copy of a topic node's topic-home records (lane G, answers.md G6a). The node's store is the home. The
  hub pulls by the node's records cursor into its own entities (kind `rec_copy`, id `<topic>|<kind>|<id>|<half>`,
  bucket `hub:rec_copy:<topic>` so a topic export never carries them). The cursor is in the same write.
  Then the two digests are compared (count and sha256 over sorted `kind|id|half|version|seen_version|state`).
  If they differ, rows the node no longer has are dropped and the copy is pulled again from cursor 0, because
  records are current state and a forget leaves no row to pull.

  Node side: `answer/4` serves `records_home`, `records_digest` and `records_keys` (through `CopyCheck.answer/4`).
  Hub side: `sync/1` returns `{:ok, %{"state" => "same" | "resynced" | "differs", "count", "hash"}}` or
  `{:error, reason}`. `"differs"` means the node changed while it was being pulled; the next check catches up.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.Records.{Kinds, Record, Store}
  alias Polianka.TopicLink.CopyCheck

  @kind "rec_copy"
  @cursor_kind "rec_copy_cursor"
  @limit 500
  @pages 40
  @max_keys 50_000

  @doc "Topic-home kinds: the ones a node's store is the home of."
  def home_kinds, do: for({k, %{home: :topic}} <- Kinds.all(), do: k)

  # ---- node side ----

  def answer(store, _topic, "records_home", %{"cursor" => c} = args) when is_integer(c) and c >= 0 do
    limit = min(args["limit"] || @limit, @limit)
    {recs, next} = Store.since(store, c, [kinds: home_kinds()], limit)
    {:ok, %{"records" => Enum.map(recs, &Record.to_map/1), "cursor" => next}}
  end

  def answer(store, topic, "records_digest", _args), do: {:ok, digest(Enum.map(home(store, topic), &line/1))}

  def answer(store, topic, "records_keys", _args) do
    keys = store |> home(topic) |> Enum.map(&key(topic, &1))

    if length(keys) > @max_keys,
      do: {:error, "too many records: #{length(keys)}"},
      else: {:ok, %{"keys" => keys}}
  end

  def answer(_store, _topic, q, _args), do: {:error, "unknown question #{inspect(q)}"}

  # a node's store is its topic's home, so every topic-home row in it is that topic's (the topic column may be unset)
  defp home(store, _topic), do: Store.list(store, kinds: home_kinds())

  # ---- hub side ----

  @doc "Bring the hub copy of `topic` up to the node's records. `env`: `store`, `topic`, `ask` (fn q, args)."
  def sync(%{store: store, topic: topic, ask: ask}) do
    with {:ok, _} <- pull(store, topic, ask, cursor(store, topic), @pages),
         {:ok, theirs} <- ask_map(ask, "records_digest", %{}) do
      ours = local_digest(store, topic)

      if same?(ours, theirs), do: {:ok, Map.put(ours, "state", "same")}, else: resync(store, topic, ask)
    end
  end

  @doc "The hub's copied records of `topic`, as `%Record{}`s."
  def copied(store, topic) do
    case Reader.entities(store, @kind, bucket(topic)) do
      rows when is_list(rows) -> for {_, m} <- rows, {:ok, r} <- [Record.from_map(m)], do: r
      _ -> []
    end
  end

  defp resync(store, topic, ask) do
    case ask_map(ask, "records_keys", %{}) do
      {:ok, %{"keys" => keys}} when is_list(keys) -> refill(store, topic, ask, MapSet.new(keys))
      {:ok, other} -> {:error, "bad records_keys answer: #{inspect(other, limit: 5)}"}
      e -> e
    end
  end

  # drop rows the node no longer has, then pull everything again from cursor 0
  defp refill(store, topic, ask, keep) do
    drop = for r <- copied(store, topic), not MapSet.member?(keep, key(topic, r)), do: {@kind, key(topic, r), nil, nil}
    :ok = EventStore.entity_put_many(store, drop ++ [cursor_row(topic, 0)])

    with {:ok, _} <- pull(store, topic, ask, 0, @pages),
         {:ok, theirs} <- ask_map(ask, "records_digest", %{}) do
      ours = local_digest(store, topic)
      {:ok, Map.put(ours, "state", if(same?(ours, theirs), do: "resynced", else: "differs"))}
    end
  end

  defp pull(_store, _topic, _ask, cursor, 0), do: {:ok, cursor}

  defp pull(store, topic, ask, cursor, pages) do
    case ask_map(ask, "records_home", %{"cursor" => cursor, "limit" => @limit}) do
      {:ok, %{"records" => maps, "cursor" => next}} when is_list(maps) and is_integer(next) ->
        page(store, topic, ask, {cursor, pages}, {maps, next})

      {:ok, other} ->
        {:error, "bad records_home answer: #{inspect(other, limit: 5)}"}

      e ->
        e
    end
  end

  defp page(store, topic, ask, {cursor, pages}, {maps, next}) do
    rows = for m <- maps, {:ok, r} <- [Record.from_map(m)], do: {@kind, key(topic, r), bucket(topic), m}
    :ok = EventStore.entity_put_many(store, rows ++ [cursor_row(topic, next)])

    if length(maps) >= @limit and next > cursor,
      do: pull(store, topic, ask, next, pages - 1),
      else: {:ok, next}
  end

  defp ask_map(ask, q, args) do
    CopyCheck.asker(ask).(q, args)
  end

  defp cursor(store, topic) do
    case Reader.entity_get(store, @cursor_kind, topic) do
      %{"cursor" => c} when is_integer(c) -> c
      _ -> 0
    end
  end

  defp cursor_row(topic, c), do: {@cursor_kind, topic, "hub:rec_copy", %{"cursor" => c}}

  defp local_digest(store, topic), do: digest(Enum.map(copied(store, topic), &line/1))

  defp same?(a, b), do: a["count"] == b["count"] and a["hash"] == b["hash"]

  defp digest(lines) do
    sorted = Enum.sort(lines)
    %{"count" => length(sorted), "hash" => :crypto.hash(:sha256, sorted) |> Base.encode16(case: :lower)}
  end

  defp line(%Record{} = r), do: "#{r.kind}|#{r.id}|#{r.half}|#{r.version}|#{r.seen_version}|#{r.state}\n"
  defp key(topic, %Record{} = r), do: "#{topic}|#{r.kind}|#{r.id}|#{r.half}"
  defp bucket(topic), do: "hub:rec_copy:" <> topic
end
