defmodule Polianka.Records.Monitors.Log do
  @moduledoc """
  Breach counts for the monitors (spec c14, c13 step d): `add/4` keeps one entry per breach in a public ETS table
  owned by the node's `Monitors.Server` and casts the JSON line `{"at", "prop", "topic", "meta"}` to that owner,
  which appends it to `monitors.log` (rotated at 5 MB to `monitors.log.1`), so the caller never waits on the file.
  `open/2` reloads the file at start, so a restart does not zero the 3-day window. Without the table (no server on
  this node) a breach goes to telemetry only. `add/4` never raises: a breach report must not crash its caller.
  """

  alias Polianka.Persist.Raw

  @table :polianka_records_monitors_log
  @max_bytes 5_000_000

  @doc "Create (or reuse) the table, remember `file` (nil = memory only), load its lines newer than `keep_ms`."
  def open(file, keep_ms, now \\ System.system_time(:millisecond)) do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :ordered_set])
    :ets.insert(@table, {:file, file})
    if file, do: Enum.each([file <> ".1", file], &load(&1, now - keep_ms))
    prune(keep_ms, now)
    :ok
  end

  @doc "Count one breach of `prop` on `topic`."
  def add(prop, topic, meta \\ %{}, now \\ System.system_time(:millisecond)) do
    meta = Map.new(meta, fn {k, v} -> {to_string(k), safe(v)} end)
    # the owner may die between any two of these calls: the insert then raises ArgumentError, caught below
    :ets.insert(@table, {{now, System.unique_integer([:monotonic])}, prop, topic, meta})
    line = %{"at" => now, "prop" => prop, "topic" => topic, "meta" => meta}
    owner = :ets.info(@table, :owner)

    cond do
      file() == nil -> :ok
      owner == self() -> write(line)
      is_pid(owner) -> GenServer.cast(owner, {:log_line, line})
      true -> :ok
    end

    :ok
  catch
    kind, reason -> Polianka.Safe.fallback(:log_add, kind, reason, :ok)
  end

  @doc "Append one breach line to the file (run by the table owner, off the reporting process)."
  def write(line), do: write(file(), line)

  @doc "Breaches per property in the last `window_ms`."
  def counts(window_ms, now \\ System.system_time(:millisecond)) do
    entries(now - window_ms) |> Enum.frequencies_by(&elem(&1, 1))
  end

  @doc "The latest `n` breaches of `prop`, newest first: `%{at, topic, meta}`."
  def recent(prop, n \\ 5) do
    entries(0)
    |> Enum.filter(&(elem(&1, 1) == prop))
    |> Enum.reverse()
    |> Enum.take(n)
    |> Enum.map(fn {{at, _}, _, topic, meta} -> %{at: at, topic: topic, meta: meta} end)
  end

  @doc "Drop breaches older than `keep_ms`."
  def prune(keep_ms, now \\ System.system_time(:millisecond)) do
    if :ets.whereis(@table) != :undefined do
      :ets.select_delete(@table, [{{{:"$1", :_}, :_, :_, :_}, [{:<, :"$1", now - keep_ms}], [true]}])
    end

    :ok
  end

  @doc "Remove every breach (tests)."
  def clear do
    if :ets.whereis(@table) != :undefined, do: :ets.match_delete(@table, {{:_, :_}, :_, :_, :_})
    :ok
  end

  defp entries(since) do
    if :ets.whereis(@table) == :undefined do
      []
    else
      :ets.select(@table, [{{{:"$1", :_}, :_, :_, :_}, [{:>=, :"$1", since}], [:"$_"]}])
    end
  end

  defp file do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, :file) do
        [{:file, f}] -> f
        _ -> nil
      end
    end
  end

  defp write(nil, _line), do: :ok

  defp write(file, line) do
    if match?({:ok, %{size: s}} when s > @max_bytes, File.stat(file)), do: Raw.rename(:log, file, file <> ".1")
    _ = Raw.append(:log, file, JSON.encode!(line) <> "\n")
    :ok
  rescue
    e -> Polianka.Safe.fallback(:log_write, :error, e, :ok)
  end

  defp load(file, since) do
    case File.read(file) do
      {:ok, body} ->
        for line <- String.split(body, "\n", trim: true),
            {:ok, %{"at" => at, "prop" => p} = m} <- [JSON.decode(line)],
            is_integer(at) and at >= since do
          :ets.insert(@table, {{at, System.unique_integer([:monotonic])}, p, m["topic"], m["meta"] || %{}})
        end

      _ ->
        :ok
    end
  end

  defp safe(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp safe(v), do: inspect(v, limit: 20)
end
