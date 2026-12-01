defmodule Polianka.Topic.Transcript do
  @moduledoc false
  require Logger
  alias Polianka.EventStore.Reader

  @kind "transcript_entry"
  @owner_query "SELECT topic FROM events WHERE node = ?1 ORDER BY rowid LIMIT 1"
  @attempts 3
  @wait_ms 100

  @doc false
  def owner_query, do: @owner_query

  # TS sends summaries in branch order, without ord. Use overlaps as anchors so
  # reconnect tails and pulled history can fill gaps instead of appending duplicates.
  def put(store, store_name, topic, node, entries, since) when is_binary(node) and is_list(entries) do
    case batch(entries) do
      [] -> :ok
      batch -> put_batch(store, store_name, topic, node, batch, since)
    end
  end

  def put(_, _, _, _, _, _), do: :ok

  # a store read or write timeout is transient: retry the batch, then count and log what is still lost
  def put_retried(store, store_name, topic, node, entries, since) do
    case retry(fn -> put(store, store_name, topic, node, entries, since) end) do
      :ok ->
        :ok

      {:error, e} = err ->
        Polianka.Counters.fallback(:transcript_dropped, {topic, node, length(entries), e})
        Logger.error("transcript of #{node} in #{topic} dropped #{length(entries)} entries: #{inspect(e)}")
        err
    end
  end

  @doc "Run `put` until it returns :ok, up to `attempts` tries, doubling `wait` between them."
  def retry(put, attempts \\ @attempts, wait \\ @wait_ms) do
    case put.() do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      _failed when attempts > 1 ->
        Process.sleep(wait)
        retry(put, attempts - 1, wait * 2)

      {:error, _} = err ->
        err

      other ->
        {:error, other}
    end
  end

  defp batch(entries) do
    entries
    |> Enum.filter(fn
      %{"entry_id" => id} when is_binary(id) -> id != ""
      _ -> false
    end)
    |> Enum.uniq_by(& &1["entry_id"])
  end

  # A new child may stream before its first durable event. Accept unknown nodes,
  # but never overwrite an already-recorded node from a different topic.
  defp put_batch(store, store_name, topic, node, batch, since) do
    with {:ok, owner} when owner in [[], [[topic]]] <- owner(store_name, node),
         {:ok, old} <- cached_rows(store_name, node) do
      write(store, store_name, node, batch, old, since)
    else
      {:ok, [[_foreign]]} -> :ok
      error -> error
    end
  end

  defp write(store, store_name, node, batch, old, since) do
    anchor = if since == :start, do: :start, else: get_in(old, [since, "ord"])
    {updated, _} = merge(batch, old, node, anchor)

    writes =
      for {id, row} <- updated, old[id] != row do
        {@kind, "#{node}/#{id}", node, row}
      end

    result = if writes == [], do: :ok, else: store.entity_put_many(store_name, writes)

    case result do
      :ok -> remember(node, updated)
      {:ok, _} -> remember(node, updated)
      _ -> forget(node)
    end

    result
  end

  # Reconnect snapshots repeat every few seconds per node. Reading all of a node's
  # entries through the single store writer each time stalls the store under a
  # reconnect storm, so the calling topic server keeps the last rows of its most
  # recent nodes (only it writes them) and reads the store once per node.
  @cache_nodes 8

  defp owner(store_name, node) do
    if List.keymember?(Process.get({__MODULE__, :cache}, []), node, 0),
      do: {:ok, []},
      else: Reader.q(store_name, @owner_query, [node], 5_000)
  end

  defp cached_rows(store_name, node) do
    cache = Process.get({__MODULE__, :cache}, [])

    case List.keyfind(cache, node, 0) do
      {^node, rows} ->
        {:ok, rows}

      nil ->
        case Reader.entities(store_name, @kind, node) do
          rows when is_list(rows) -> {:ok, Map.new(rows, fn {_, row} -> {row["entry_id"], row} end)}
          error -> error
        end
    end
  end

  defp remember(node, rows) do
    cache = Process.get({__MODULE__, :cache}, []) |> List.keydelete(node, 0)
    Process.put({__MODULE__, :cache}, Enum.take([{node, rows} | cache], @cache_nodes))
  end

  @doc false
  def forget(node),
    do: Process.put({__MODULE__, :cache}, List.keydelete(Process.get({__MODULE__, :cache}, []), node, 0))

  defp merge([], rows, _node, anchor), do: {rows, anchor}

  defp merge([entry | rest], rows, node, anchor) do
    id = entry["entry_id"]
    cur = get_in(rows, [id, "ord"])

    {ord, rows} = place(rows, rest, entry, cur, anchor)
    entry = keep_full_args(entry, get_in(rows, [id, "body"]))

    row = %{
      "node" => node,
      "entry_id" => id,
      "ord" => ord,
      "ts" => entry["ts"] || "",
      "kind" => entry["kind"] || "system",
      "role" => entry["role"],
      "body" => entry
    }

    merge(rest, Map.put(rows, id, row), node, ord)
  end

  defp place(rows, _rest, _entry, cur, anchor) when is_integer(cur) and (not is_integer(anchor) or cur > anchor),
    do: {cur, rows}

  defp place(rows, rest, entry, _cur, anchor) do
    at =
      if is_integer(anchor) do
        anchor + 1
      else
        Enum.find_value(rest, &get_in(rows, [&1["entry_id"], "ord"])) ||
          ts_ord(rows, anchor, entry["ts"]) ||
          unanchored_ord(rows, anchor)
      end

    {at,
     Map.new(rows, fn {key, row} ->
       {key, if(row["ord"] >= at, do: %{row | "ord" => row["ord"] + 1}, else: row)}
     end)}
  end

  # A later short snapshot must not replace args recovered by a full-entry pull.
  defp keep_full_args(%{"tool" => %{"args_cut" => _}} = entry, %{"tool" => %{"args" => _} = old_tool}) do
    if Map.has_key?(old_tool, "args_cut"), do: entry, else: Map.put(entry, "tool", old_tool)
  end

  defp keep_full_args(entry, _old), do: entry

  # A new entry without an anchor goes before the first row stamped later than it (both ISO
  # timestamps), so a late-arriving entry (a TUI prompt read from history) lands in time order.
  defp ts_ord(_rows, :start, _ts), do: nil

  defp ts_ord(rows, _anchor, ts) do
    if iso?(ts) do
      rows
      |> Map.values()
      |> Enum.filter(&(iso?(&1["ts"]) and &1["ts"] > ts))
      |> Enum.map(& &1["ord"])
      |> Enum.min(fn -> nil end)
    end
  end

  defp iso?(<<y::binary-size(4), "-", _::binary-size(2), "-", _::binary-size(2), "T", _::binary>>), do: y =~ ~r/^\d{4}$/
  defp iso?(_), do: false

  defp unanchored_ord(rows, :start) do
    rows |> Map.values() |> Enum.map(& &1["ord"]) |> Enum.min(fn -> 0 end)
  end

  defp unanchored_ord(rows, _) do
    Enum.reduce(rows, -1, fn {_, row}, max_ord -> max(row["ord"], max_ord) end) + 1
  end
end
