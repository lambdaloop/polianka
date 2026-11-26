defmodule Polianka.Topic.Tables do
  @moduledoc """
  Per-topic read tables. One public ETS `:ordered_set` per topic, rows keyed `{table, key}` (and `{{:slim, table}, key}`
  for the slim sessions rows), so a table read is a prefix select in primary-key order and the number of ETS tables
  grows with topics, not with topics x 40 tables. `Polianka.Topic.TableSync` (inside Topic.Server) writes; every
  reader is a plain `:ets` call, no process hop.

  This process owns the tables and the meta table `:polianka_topic_tables`, so a Topic.Server crash leaves the rows
  readable (stale by at most the events it had not folded yet, `seq/1` says which). It is never in the read path: only
  `ensure/1` (once per topic) calls it. A table is `ready?/1` once a full snapshot was written; readers fall back to the
  Topic.Server path until then. Meta rows: `{{:tab, topic}, tid}`, `{{:seq, topic}, n}`, `{{:ready, topic}, bool}`.
  """
  use GenServer

  @meta :polianka_topic_tables
  @slim_drop ~w(effective_access access sandbox prompt)
  @slim_tables ["sessions"]
  @call_timeout 5_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    if :ets.whereis(@meta) == :undefined, do: :ets.new(@meta, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:create, topic}, _from, st) do
    tid =
      case :ets.lookup(@meta, {:tab, topic}) do
        [{_, tid}] -> tid
        [] -> tid = :ets.new(:topic_tables, [:ordered_set, :public, read_concurrency: true]); :ets.insert(@meta, [{{:tab, topic}, tid}, {{:ready, topic}, false}]); tid
      end

    {:reply, tid, st}
  end

  def handle_call({:drop, topic}, _from, st) do
    with [{_, tid}] <- :ets.lookup(@meta, {:tab, topic}), do: :ets.delete(tid)
    :ets.match_delete(@meta, {{:_, topic}, :_})
    {:reply, :ok, st}
  end

  @doc "The table of `topic`, created on first use. Calls the owner once per topic (never from a reader)."
  def ensure(topic) do
    case tab(topic) do
      nil -> call({:create, topic})
      tid -> tid
    end
  end

  @doc "Forget a topic's tables (tests, topic deleted)."
  def drop(topic), do: call({:drop, topic})

  defp call(msg) do
    GenServer.call(__MODULE__, msg, @call_timeout)
  catch
    :exit, {:noproc, _} ->
      # hot-loaded node: the owner is not in the tree yet, start it once
      start_owner()
      retry(msg)

    :exit, reason ->
      raise "topic tables unavailable: #{inspect(reason)}"
  end

  defp retry(msg) do
    GenServer.call(__MODULE__, msg, @call_timeout)
  catch
    :exit, reason -> raise "topic tables unavailable: #{inspect(reason)}"
  end

  defp start_owner do
    Supervisor.start_child(Polianka.Core.Supervisor, %{id: __MODULE__, start: {__MODULE__, :start_link, [nil]}})
  catch
    :exit, _ -> :ignore
  end

  # ---- writes (Topic.Server) ----

  @doc "Replace every row with `rows` (`[{table, key, row}]`) and mark the topic ready at `seq`."
  def rebuild(topic, rows, seq) do
    tid = ensure(topic)
    :ets.insert(@meta, {{:ready, topic}, false})
    :ets.delete_all_objects(tid)
    :ets.insert(tid, Enum.flat_map(rows, &entries/1))
    :ets.insert(@meta, [{{:seq, topic}, seq}, {{:ready, topic}, true}])
    :ok
  end

  @doc "Mark `topic` not ready (a Topic.Server restart: readers fall back until the next snapshot)."
  def unready(topic), do: if(tab(topic), do: :ets.insert(@meta, {{:ready, topic}, false}), else: :ok)

  @doc "Apply `[{table, key, {:put, row} | :delete}]`, then bump the table sequence to `seq`."
  def write(topic, changes, seq) do
    case tab(topic) do
      nil -> :miss
      tid ->
        {puts, dels} = Enum.split_with(changes, fn {_, _, op} -> match?({:put, _}, op) end)
        :ets.insert(tid, Enum.flat_map(puts, fn {t, k, {:put, r}} -> entries({t, k, r}) end))
        Enum.each(dels, fn {t, k, :delete} -> Enum.each(keys(t, k), &:ets.delete(tid, &1)) end)
        :ets.insert(@meta, {{:seq, topic}, seq})
        :ok
    end
  end

  defp entries({t, k, row}) do
    base = [{{t, k}, row}]
    if t in @slim_tables, do: [{{{:slim, t}, k}, slim(row)} | base], else: base
  end

  defp keys(t, k), do: if(t in @slim_tables, do: [{t, k}, {{:slim, t}, k}], else: [{t, k}])

  # keeps the one flag the sidebar reads out of sandbox (access_pending), drops the big columns
  defp slim(r) do
    pending =
      case r["sandbox"] do
        %{} = m -> m["access_pending"] == true
        b when is_binary(b) and b != "" -> Regex.match?(~r/"access_pending":\s*true/, b)
        _ -> false
      end

    r = Map.drop(r, @slim_drop)
    if pending, do: Map.put(r, "sandbox", %{"access_pending" => true}), else: r
  end

  # ---- reads (any process, ETS only) ----

  @doc "Has a full snapshot been written for `topic`?"
  def ready?(topic), do: meta({:ready, topic}) == true

  @doc "Sequence the tables reflect (`{:\"$seq\", topic}` of the spec), nil when unknown."
  def seq(topic), do: meta({:seq, topic})

  @doc "`{:ok, rows}` sorted by primary key, or `:miss` when the topic is not ready."
  def rows(topic, table), do: read(topic, table)

  @doc "Slim rows of `table` (`sessions` only), `:miss` when not ready or not a slim table."
  def slim_rows(topic, table) when table in @slim_tables, do: read(topic, {:slim, table})
  def slim_rows(_, _), do: :miss

  @doc "`{:ok, row | nil}` by primary key, `:miss` when not ready."
  def row(topic, table, key) do
    with true <- ready?(topic), tid when tid != nil <- tab(topic), do: lookup(tid, {table, key}), else: (_ -> :miss)
  end

  @doc "`{:ok, rows}` of `table` matching an ETS match-spec guard list on the row (`$1`), or `:miss`."
  def select(topic, table, guards) do
    with true <- ready?(topic), tid when tid != nil <- tab(topic) do
      {:ok, stable(topic, fn -> safe(fn -> :ets.select(tid, [{{{table, :_}, :"$1"}, guards, [:"$1"]}]) end, []) end)}
    else
      _ -> :miss
    end
  end

  defp read(topic, name) do
    with true <- ready?(topic), tid when tid != nil <- tab(topic) do
      {:ok, stable(topic, fn -> safe(fn -> :ets.select(tid, [{{{name, :_}, :"$1"}, [], [:"$1"]}]) end, []) end)}
    else
      _ -> :miss
    end
  end

  # A multi-key read is torn if a write lands mid-select: re-read while the table seq moves (bounded).
  defp stable(topic, f, tries \\ 3) do
    s = seq(topic)
    r = f.()
    if tries > 1 and seq(topic) != s, do: stable(topic, f, tries - 1), else: r
  end

  defp lookup(tid, key), do: safe(fn -> (case :ets.lookup(tid, key) do [{_, r}] -> {:ok, r}; [] -> {:ok, nil} end) end, :miss)

  defp tab(topic), do: meta({:tab, topic})

  defp meta(key) do
    case :ets.whereis(@meta) do
      :undefined -> nil
      _ -> safe(fn -> (case :ets.lookup(@meta, key) do [{_, v}] -> v; [] -> nil end) end, nil)
    end
  end

  defp safe(f, default) do
    f.()
  rescue
    ArgumentError -> default
  end
end
