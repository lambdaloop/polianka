defmodule PoliankaWeb.Attention.Typed do
  @moduledoc """
  What Lili last typed in a session (the Loose ends page): the newest user message that is not a hub or
  agent message (those start with `[polianka`), without the `[Lili · date time]` header the hub puts in front
  of her messages. `last/1` is `%{text, at}` (`at` unix seconds or nil) or nil. Results are cached for a
  minute per session, `many/1` reads several sessions in parallel with a short timeout each.
  """
  alias PoliankaWeb.Read

  @tab :polianka_typed
  @ttl 60
  @max 280

  @doc "Last typed message of each node: `%{nid => %{text, at} | nil}`."
  def many(nids) do
    nids
    |> Task.async_stream(&{&1, last(&1)}, max_concurrency: 8, timeout: 2_000, on_timeout: :kill_task)
    |> Enum.reduce(%{}, fn
      {:ok, {nid, v}}, acc -> Map.put(acc, nid, v)
      _, acc -> acc
    end)
  end

  def last(nid) do
    now = System.os_time(:second)
    tab()

    case :ets.lookup(@tab, nid) do
      [{_, at, v}] when now - at < @ttl ->
        v

      _ ->
        v = fetch(nid)
        :ets.insert(@tab, {nid, now, v})
        v
    end
  rescue
    _ -> nil
  end

  defp fetch(nid) do
    sql =
      "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND " <>
        "json_extract(data, '$.kind') = 'user' ORDER BY json_extract(data, '$.ord') DESC LIMIT 12"

    case Read.q(sql, [nid], 1_500) do
      {:ok, rows} -> Enum.find_value(rows, fn [d] -> d |> Jason.decode!() |> typed() end)
      _ -> nil
    end
  end

  @doc "The typed message of one transcript entry, or nil when it is not Lili's own words."
  def typed(%{} = e) do
    text = to_string(get_in(e, ["body", "text"]) || e["text"] || "")
    body = strip(text)

    if String.starts_with?(text, "[polianka") or body == "" do
      nil
    else
      %{text: clip(body), at: unix(e["ts"])}
    end
  end

  def typed(_), do: nil

  @doc "Drop the leading `[Lili · …]` header line."
  def strip(text) do
    text = String.trim(text)

    case Regex.run(~r/\A\[Lili\b[^\]]*\]\s*(.*)\z/su, text) do
      [_, rest] -> String.trim(rest)
      _ -> text
    end
  end

  defp clip(t) do
    t = Polianka.ContextRef.strip_deep(t)
    if String.length(t) > @max, do: String.slice(t, 0, @max) <> "…", else: t
  end

  defp unix(n) when is_integer(n), do: if(n > 10_000_000_000, do: div(n, 1000), else: n)
  defp unix(n) when is_float(n), do: unix(round(n))

  defp unix(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt)
      _ -> nil
    end
  end

  defp unix(_), do: nil

  defp tab do
    case :ets.whereis(@tab) do
      :undefined ->
        me = self()
        ref = make_ref()

        spawn(fn ->
          try do
            :ets.new(@tab, [:named_table, :public, :set, read_concurrency: true])
            send(me, {ref, :ok})
            Process.sleep(:infinity)
          rescue
            ArgumentError -> send(me, {ref, :ok})
          end
        end)

        receive do
          {^ref, :ok} -> :ok
        after
          1_000 -> :ok
        end

      _ ->
        :ok
    end
  end
end
