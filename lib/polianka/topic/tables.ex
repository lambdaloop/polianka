defmodule Polianka.Topic.Tables do
  @moduledoc """
  Per-topic read tables. One public ETS `:ordered_set` per topic, rows keyed `{table, key}` (and `{{:slim, table}, key}`
  for the slim sessions rows), so a table read is a prefix select in primary-key order and the number of ETS tables
  grows with topics, not with topics x 40 tables. `Polianka.Topic.TableSync` (inside Topic.Server) writes; every
  reader is a plain `:ets` call, no process hop.

  The rows are the projection: `Polianka.Projection.Store` is a handle on this table, the reducers read it and
  Topic.Server commits each folded event to it (`write/3`). This process owns the tables and the meta table
  `:polianka_topic_tables`, so a Topic.Server crash leaves the rows readable (stale by at most the events it had not
  folded yet, `seq/1` says which). It is never in the read path: only `ensure/1` (once per topic) calls it. A table
  is `ready?/1` once Topic.Server finished restoring it (`reset/1`, `load/2`, `ready/2`); a reader that finds it not
  ready waits for the server (`Polianka.Topic.rows/2`). Meta rows: `{{:tab, topic}, tid}`, `{{:seq, topic}, n}`,
  `{{:ready, topic}, bool}`.
  """
  use GenServer

  @meta :polianka_topic_tables
  @slim_drop ~w(effective_access access sandbox prompt)
  @slim_tables ["sessions"]
  # A standalone owner (see start_owner/0) gives way to the supervised one: its tables die with it and the
  # topic servers that watch it (watch/0) stop and restore on the new tables.
  def start_link(_) do
    with pid when is_pid(pid) <- Process.whereis(__MODULE__), do: stop_standalone(pid)
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  defp stop_standalone(pid) do
    GenServer.stop(pid, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(_) do
    if :ets.whereis(@meta) == :undefined, do: :ets.new(@meta, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Monitor the owner. The tables are the topics' projections and die with it, so a Topic.Server that watches
  gets `{:DOWN, ref, ...}` when its handle goes stale (it stops and restores from checkpoint + store).
  Returns the monitor ref (an immediate DOWN when the owner is already gone).
  """
  def watch, do: Process.monitor(Process.whereis(__MODULE__) || spawn(fn -> :ok end))

  @impl true
  def handle_call({:create, topic}, _from, st) do
    tid =
      case :ets.lookup(@meta, {:tab, topic}) do
        [{_, tid}] ->
          tid

        [] ->
          tid = :ets.new(:topic_tables, [:ordered_set, :public, read_concurrency: true])
          :ets.insert(@meta, [{{:tab, topic}, tid}, {{:ready, topic}, false}])
          tid
      end

    {:reply, tid, st}
  end

  def handle_call({:drop, topic}, _from, st) do
    with [{_, tid}] <- :ets.lookup(@meta, {:tab, topic}), do: delete_table(tid)
    :ets.match_delete(@meta, {{:_, topic}, :_})
    {:reply, :ok, st}
  end

  # a table that is already gone (an owner that died and was replaced) is not an error when forgetting it
  defp delete_table(tid) do
    :ets.delete(tid)
  rescue
    ArgumentError -> true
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
    GenServer.call(__MODULE__, msg, Polianka.Config.get(:tables_call_ms))
  catch
    :exit, {:noproc, _} ->
      # hot-loaded node: the owner is not in the tree yet, start it once
      start_owner()
      retry(msg)

    :exit, reason ->
      raise "topic tables unavailable: #{inspect(reason)}"
  end

  defp retry(msg) do
    GenServer.call(__MODULE__, msg, Polianka.Config.get(:tables_call_ms))
  catch
    :exit, reason -> raise "topic tables unavailable: #{inspect(reason)}"
  end

  # hot-loaded node: a child of the core supervisor. Without a core (a node that only runs topics) the owner is
  # started on its own, unlinked, so it outlives the process that happened to need it first.
  defp start_owner do
    case Process.whereis(Polianka.Core.Supervisor) do
      nil -> GenServer.start(__MODULE__, nil, name: __MODULE__)
      _ -> Supervisor.start_child(Polianka.Core.Supervisor, %{id: __MODULE__, start: {__MODULE__, :start_link, [nil]}})
    end
  catch
    :exit, _ -> :ignore
  end

  # ---- writes (Topic.Server) ----

  @doc "Replace every row with `rows` (`[{table, key, row}]`) and mark the topic ready at `seq`."
  def rebuild(topic, rows, seq) do
    tid = reset(topic)
    load(topic, rows)
    ready(topic, seq)
    tid
  end

  @doc "Start a (re)store: the table of `topic` (created on first use), emptied and not ready. Returns the table."
  def reset(topic) do
    tid = ensure(topic)
    :ets.insert(@meta, [{{:ready, topic}, false}, {{:seq, topic}, 0}])
    bump(topic)
    :ets.delete_all_objects(tid)
    bump(topic)
    tid
  end

  @doc "Insert `rows` (`[{table, key, row}]`) without touching ready/seq (checkpoint import)."
  def load(topic, rows) do
    case tab(topic) do
      nil ->
        :miss

      tid ->
        rows
        |> Stream.chunk_every(2_000)
        |> Enum.each(fn chunk -> :ets.insert(tid, Enum.flat_map(chunk, &entries/1)) end)
    end
  end

  @doc "Mark `topic` ready at `seq`: the restore is complete."
  def ready(topic, seq), do: :ets.insert(@meta, [{{:seq, topic}, seq}, {{:ready, topic}, true}])

  @doc "Mark `topic` not ready (a Topic.Server restart: readers fall back until the next snapshot)."
  def unready(topic), do: if(tab(topic), do: :ets.insert(@meta, {{:ready, topic}, false}), else: :ok)

  @doc """
  Apply `[{table, key, {:put, row} | :delete}]`, then set the table sequence to `seq`. The writes are bracketed by the
  generation counter (`{:gen, topic}`, odd while a write is in flight) so a multi-row read can tell it was torn.
  """
  def write(topic, changes, seq) do
    case tab(topic) do
      nil ->
        :miss

      tid ->
        {puts, dels} = Enum.split_with(changes, fn {_, _, op} -> match?({:put, _}, op) end)
        bump(topic)
        :ets.insert(tid, Enum.flat_map(puts, fn {t, k, {:put, r}} -> entries({t, k, r}) end))
        Enum.each(dels, fn {t, k, :delete} -> Enum.each(keys(t, k), &:ets.delete(tid, &1)) end)
        bump(topic)
        :ets.insert(@meta, {{:seq, topic}, seq})
        :ok
    end
  end

  # generation counter: odd while the (single) writer of the topic is changing rows, even when the rows are at rest
  defp bump(topic), do: :ets.update_counter(@meta, {:gen, topic}, 1, {{:gen, topic}, 0})

  defp entries({t, k, row}) do
    # `_rowid` is only the key of ledger_status_log while a reducer builds the row
    base = [{{t, k}, Map.delete(row, "_rowid")}]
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

  @doc "The ETS table of `topic` once it is ready, else nil (the handle of a Store-backed projection)."
  def handle(topic), do: if(ready?(topic), do: tab(topic))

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
  def select(topic, table, guards), do: select_rows(topic, {table, :_}, guards)

  defp read(topic, name), do: select_rows(topic, {name, :_}, [])

  defp select_rows(topic, key, guards) do
    with true <- ready?(topic), tid when tid != nil <- tab(topic) do
      stable(topic, fn -> :ets.select(tid, [{{key, :"$1"}, guards, [:"$1"]}]) end)
    else
      _ -> :miss
    end
  end

  # A multi-row read is torn when a write lands mid-select (the writer inserts, then deletes, then sets the seq). The
  # generation must be even (no write in flight) and the same after the select as before it. A table that went away
  # mid-read, or a write that never settles within the budget, is a `:miss`: the caller then waits for the server
  # (`Polianka.Topic.rows/2`), whose write is done by the time it answers.
  @read_tries 200
  defp stable(topic, f, tries \\ @read_tries) do
    g = gen(topic)

    if rem(g, 2) == 0 do
      r = f.()
      if gen(topic) == g, do: {:ok, r}, else: retry_read(topic, f, tries)
    else
      retry_read(topic, f, tries)
    end
  rescue
    ArgumentError -> :miss
  end

  defp retry_read(_topic, _f, tries) when tries <= 1, do: :miss

  defp retry_read(topic, f, tries) do
    :erlang.yield()
    stable(topic, f, tries - 1)
  end

  defp gen(topic), do: meta({:gen, topic}) || 0

  defp lookup(tid, key),
    do:
      safe(
        fn ->
          case :ets.lookup(tid, key) do
            [{_, r}] -> {:ok, r}
            [] -> {:ok, nil}
          end
        end,
        :miss
      )

  defp tab(topic), do: meta({:tab, topic})

  defp meta(key) do
    case :ets.whereis(@meta) do
      :undefined ->
        nil

      _ ->
        safe(
          fn ->
            case :ets.lookup(@meta, key) do
              [{_, v}] -> v
              [] -> nil
            end
          end,
          nil
        )
    end
  end

  defp safe(f, default) do
    f.()
  rescue
    ArgumentError -> default
  end
end
