defmodule Polianka.TopicLink.RecordsLink do
  @moduledoc """
  Records over the topic link (lane G, spec c14 G6b): a topic node reads the hub-home records it owns and writes
  their seen halves back, through `ask` frames (`Polianka.TopicLink.Proto.ask/3`) answered by the hub:

    * `records_since` `%{"cursor", "owner", "kinds", "limit"}` -> `%{"records" => [record maps], "cursor" => next}`
      (`Polianka.Records.Store.since/4`, owner one of the node's identities);
    * `records_see` `%{"writer", "items" => [%{"kind", "id", "seen_version", "state", "reason", "data"}]}` ->
      `%{"acked" => ["kind:id"], "refused" => [%{"ref", "error"}]}` (`Polianka.Records.Store.see/5`, the writer is
      one of the node's identities).

  The node of `topic` may act as `node:<topic>` only; a machine agent reaches the hub through its own link.
  """

  alias Polianka.Records.{Record, Store}
  alias Polianka.TopicNode.Link

  @max_limit 500
  @max_items 200

  @doc "The identities the node of `topic` may read and write as."
  def identities(topic), do: ["node:" <> topic]

  # ---- node side ----

  @doc """
  From the topic node: hub-home records owned by `node:<topic>` changed after `cursor` (`kinds` optional), through
  the node's `Polianka.TopicNode.Link`. `{:ok, {[Record.t()], next_cursor}}` or `{:error, reason}`.
  """
  def since(link, topic, cursor, opts \\ []) do
    args = %{"owner" => "node:" <> topic, "cursor" => cursor, "limit" => opts[:limit] || @max_limit}
    args = if opts[:kinds], do: Map.put(args, "kinds", opts[:kinds]), else: args

    with {:ok, %{"records" => recs, "cursor" => next}} <- Link.ask(link, "records_since", args) do
      {:ok, {for(m <- recs, {:ok, r} <- [Record.from_map(m)], do: r), next}}
    end
  end

  @doc "From the topic node: write seen halves of hub-home records as `node:<topic>` (see `serve/4` `records_see`)."
  def see(link, topic, items) when is_list(items) do
    Link.ask(link, "records_see", %{"writer" => "node:" <> topic, "items" => items})
  end

  # ---- hub side ----

  @doc "Answer a node's question from the hub store: `{:ok, map}` or `{:error, text}`."
  def serve(store, topic, "records_since", args) do
    owner = args["owner"] || "node:" <> topic
    cursor = args["cursor"] || 0
    limit = min(args["limit"] || @max_limit, @max_limit)

    cond do
      owner not in identities(topic) ->
        {:error, "not yours: #{owner}"}

      not is_integer(cursor) or cursor < 0 ->
        {:error, "bad cursor"}

      true ->
        filters = [owner: owner] ++ if(is_list(args["kinds"]), do: [kinds: args["kinds"]], else: [])
        {recs, next} = Store.since(store, cursor, filters, limit)
        {:ok, %{"records" => Enum.map(recs, &Record.to_map/1), "cursor" => next}}
    end
  end

  def serve(store, topic, "records_see", %{"writer" => writer, "items" => items})
      when is_list(items) and length(items) <= @max_items do
    if writer in identities(topic) do
      {acked, refused} =
        Enum.reduce(items, {[], []}, fn item, {ok, bad} ->
          ref = "#{item["kind"]}:#{item["id"]}"

          case see_one(store, writer, item) do
            {:ok, _} -> {[ref | ok], bad}
            e -> {ok, [%{"ref" => ref, "error" => inspect(e)} | bad]}
          end
        end)

      {:ok, %{"acked" => Enum.reverse(acked), "refused" => Enum.reverse(refused)}}
    else
      {:error, "not yours: #{writer}"}
    end
  end

  # `Polianka.Records.Link` (node side): records owned by the node, plus `kinds` scoped to the topic
  def serve(store, topic, "records_pull", args) do
    cursor = args["cursor"] || 0
    limit = min(args["limit"] || @max_limit, @max_limit)
    kinds = args["kinds"] || []

    if is_integer(cursor) and cursor >= 0 and is_list(kinds) do
      owned = Store.since(store, cursor, [owner: "node:" <> topic], limit)
      scoped = if kinds == [], do: {[], nil}, else: Store.since(store, cursor, [topic: topic, kinds: kinds], limit)
      {recs, next} = merge_pages([owned, scoped], cursor, limit)
      {:ok, %{"records" => Enum.map(recs, &Record.to_map/1), "cursor" => next}}
    else
      {:error, "bad cursor or kinds"}
    end
  end

  def serve(store, topic, "records_push", %{"records" => maps}) when is_list(maps) and length(maps) <= @max_items do
    {acked, refused} =
      Enum.reduce(maps, {[], []}, fn m, {ok, bad} ->
        ref = "#{m["kind"]}:#{m["id"]}:#{m["half"]}"

        case push_one(store, topic, m) do
          {:ok, _} -> {[ref | ok], bad}
          e -> {ok, [%{"ref" => ref, "error" => inspect(e)} | bad]}
        end
      end)

    {:ok, %{"acked" => Enum.reverse(acked), "refused" => Enum.reverse(refused)}}
  end

  def serve(_store, _topic, q, _args), do: {:error, "unknown question #{inspect(q)}"}

  # pages from two filters after the same cursor: merged by seq, cut where the first full page ends so the next
  # cursor skips nothing
  defp merge_pages(results, cursor, limit) do
    pages = Enum.map(results, &elem(&1, 0))

    cut =
      pages
      |> Enum.filter(&(length(&1) >= limit))
      |> Enum.map(&List.last(&1).seq)
      |> Enum.min(fn -> nil end)

    # no full page: both filters were read to the end, the furthest cursor skips nothing
    far = results |> Enum.map(&elem(&1, 1)) |> Enum.filter(&is_integer/1) |> Enum.max(fn -> cursor end)

    recs =
      pages
      |> Enum.concat()
      |> Enum.uniq_by(&{&1.kind, &1.id, &1.half})
      |> Enum.filter(&(cut == nil or &1.seq <= cut))
      |> Enum.sort_by(& &1.seq)

    # a cut is the last seq of a full page, which is among recs
    {recs, cut || far}
  end

  # a seen half or a request the node owns, stored as the node wrote it
  defp push_one(store, topic, m) do
    with {:ok, %Record{} = r} <- Record.from_map(m) do
      cond do
        r.owner not in identities(topic) -> {:error, :not_yours}
        # a reload the node filed while its link was down: run (or refused past its deadline), not stored as a copy
        r.kind == "reload" and r.half == "request" -> Polianka.Records.Requests.Reload.arrived(topic, r)
        # a request keeps its sender as writer (the node only advances it): checked against the stored one
        r.half != "request" and r.writer not in identities(topic) -> {:error, :not_your_write}
        r.half not in ~w(seen request) -> {:error, :bad_half}
        true -> with :ok <- fits_stored(store, r), do: Store.write(store, "copy:node:" <> topic, [{:copy, r}])
      end
    end
  end

  # the copy op takes a record as it is, so the hub checks it against what it holds: a seen half answers a wanted
  # half the node owns, at most at its version; a request the node owns is never moved off a final state, and one
  # the hub does not hold is taken only as the node's own (its sender is the node)
  defp fits_stored(store, %Record{half: "seen"} = r) do
    w = Store.get(store, r.kind, r.id, "wanted")

    cond do
      w == nil -> {:error, :no_wanted}
      w.owner != r.owner -> {:error, :not_owner}
      not is_integer(r.seen_version) or r.seen_version > w.version -> {:error, :seen_ahead}
      true -> :ok
    end
  end

  defp fits_stored(store, %Record{half: "request"} = r) do
    cur = Store.get(store, r.kind, r.id, "request")

    cond do
      cur == nil and r.writer == r.owner -> :ok
      cur == nil -> {:error, :no_request}
      cur.owner != r.owner -> {:error, :not_owner}
      Record.final?(cur) and cur.state != r.state -> {:error, {:final, cur.state}}
      cur.writer != r.writer -> {:error, :not_your_write}
      true -> :ok
    end
  end

  defp see_one(store, writer, %{"kind" => kind, "id" => id} = item) when is_binary(kind) and is_binary(id) do
    fields =
      [seen_version: item["seen_version"], state: item["state"], reason: item["reason"], data: item["data"]]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    Store.see(store, writer, kind, id, fields)
  end

  defp see_one(_store, _writer, _item), do: {:error, :bad_item}
end
