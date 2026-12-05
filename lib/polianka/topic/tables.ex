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
  `{{:ready, topic}, bool}`, `{{:gen, topic}, n}`.

  The tables have an heir (`Polianka.Topic.Tables.Heir`): when this process crashes, ETS hands them to the heir, the
  restarted owner takes them back in `init/1` and nothing is lost. `watch/0` is therefore a monitor of the heir, not
  of the owner: a topic server only restores when its table is really gone (`intact?/1`).
  """
  use GenServer

  alias Polianka.Topic.Tables.Heir

  # vsn 3: the state is a struct. vsn 1 was nil (no @vsn), vsn 2 was %{heir: monitor ref | nil}
  @vsn 3

  defmodule State do
    @moduledoc false
    # `heir` is the monitor ref of the heir (nil while there is none)
    defstruct meta: :polianka_topic_tables, heir: nil
  end

  @meta :polianka_topic_tables
  @slim_drop ~w(effective_access access sandbox prompt)
  @slim_tables ["sessions"]
  # A standalone owner (see start_owner/0) gives way to the supervised one: its tables go to the heir and the
  # supervised owner takes them over, so the topic servers keep their tables.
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
    # the heir is a child started before this one (never started from here: the supervisor is busy starting us)
    heir = Heir.pid()
    Heir.reclaim(self())

    if :ets.whereis(@meta) == :undefined,
      do: :ets.new(@meta, [:named_table, :public, :set, read_concurrency: true] ++ heir_opt(heir))

    settle_all()
    {:ok, %State{heir: monitor_heir(heir)}}
  end

  @doc """
  Monitor what keeps the tables alive: the heir, else the owner. A Topic.Server that watches gets
  `{:DOWN, ref, ...}` when its handle may have gone stale and asks `intact?/1`: it stops and restores from checkpoint
  + store only when the table is gone. Returns the monitor ref (an immediate DOWN when there is neither).
  """
  def watch, do: Process.monitor(Heir.pid() || Process.whereis(__MODULE__) || spawn(fn -> :ok end))

  @doc "Is the table of `topic` still there (a live owner, this process or the heir)?"
  def intact?(topic) do
    case tab(topic) do
      nil -> false
      tid -> :ets.info(tid, :owner) != :undefined
    end
  rescue
    ArgumentError -> false
  end

  defp heir_opt(nil), do: []
  defp heir_opt(heir), do: [{:heir, heir, Heir.tag()}]

  defp monitor_heir(nil), do: nil
  defp monitor_heir(heir), do: Process.monitor(heir)

  # name `heir` as the heir of the meta table and every topic table (they were made before it existed or the previous
  # one died). Only the owner may set it, so this runs in this process.
  defp adopt(heir) do
    opt = {:heir, heir, Heir.tag()}

    tids = for {{:tab, _}, tid} <- :ets.tab2list(@meta), do: tid
    Enum.each([@meta | tids], &:ets.setopts(&1, opt))
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def code_change(_old, st, _extra) do
    # vsn 1 state was nil and there was no heir: start it and name it on every table (handle_info(:heir_ensure));
    # a vsn 2 map keeps the monitor of the heir it already has
    send(self(), :heir_ensure)
    {:ok, %State{heir: if(is_map(st), do: Map.get(st, :heir))}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{heir: ref} = st) do
    Process.send_after(self(), :heir, 50)
    {:noreply, %{st | heir: nil}}
  end

  def handle_info(:heir_ensure, st) do
    Heir.ensure()
    handle_info(:heir, st)
  end

  # a new heir: the supervisor restarted the one that died
  def handle_info(:heir, %{heir: nil} = st) do
    case Heir.pid() do
      nil ->
        Process.send_after(self(), :heir, 500)
        {:noreply, st}

      heir ->
        adopt(heir)
        {:noreply, %{st | heir: Process.monitor(heir)}}
    end
  end

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def handle_call({:create, topic}, _from, st) do
    tid =
      case :ets.lookup(@meta, {:tab, topic}) do
        [{_, tid}] ->
          tid

        [] ->
          opts = [:ordered_set, :public, read_concurrency: true] ++ heir_opt(Heir.pid())
          tid = :ets.new(:topic_tables, opts)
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
    Heir.ensure()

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
    bracket(topic, fn -> :ets.delete_all_objects(tid) end)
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
  def ready(topic, seq) do
    :ets.insert(@meta, [{{:seq, topic}, seq}, {{:seq_at, topic}, now_ms()}, {{:ready, topic}, true}])
  end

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
        # everything that can raise on the data is computed before the generation goes odd
        rows = Enum.flat_map(puts, fn {t, k, {:put, r}} -> entries({t, k, r}) end)
        gone = Enum.flat_map(dels, fn {t, k, :delete} -> keys(t, k) end)

        bracket(topic, fn ->
          :ets.insert(tid, rows)
          Enum.each(gone, &:ets.delete(tid, &1))
        end)

        :ets.insert(@meta, [{{:seq, topic}, seq}, {{:seq_at, topic}, now_ms()}])
        :ok
    end
  end

  # generation counter: odd while the (single) writer of the topic is changing rows, even when the rows are at rest.
  # `bracket/2` runs `f` with the counter odd and always leaves it even, also when `f` raises (a table that went away
  # mid-write): an odd counter left behind would make every multi-row read a `:miss` for good. A counter that is odd
  # on entry (a writer that was killed mid-write) is taken over, not bumped again, so it also ends even.
  defp bracket(topic, f) do
    if rem(gen(topic), 2) == 0, do: bump(topic)
    f.()
  after
    settle(topic)
  end

  defp settle(topic), do: if(rem(gen(topic), 2) == 1, do: bump(topic))

  defp bump(topic), do: :ets.update_counter(@meta, {:gen, topic}, 1, {{:gen, topic}, 0})

  # a new owner that took the meta table from the heir: a writer killed mid-write left some counters odd
  defp settle_all do
    for {{:gen, topic}, g} <- :ets.tab2list(@meta), rem(g, 2) == 1, do: settle(topic)
    :ok
  rescue
    ArgumentError -> :ok
  end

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

  @doc "Wall-clock ms when the projection of `topic` last moved to a new sequence, nil when unknown."
  def seq_at(topic), do: meta({:seq_at, topic})

  @doc "Topics whose tables are ready (any process, ETS only)."
  def ready_topics do
    case :ets.whereis(@meta) do
      :undefined -> []
      _ -> safe(fn -> :ets.select(@meta, [{{{:ready, :"$1"}, true}, [], [:"$1"]}]) end, [])
    end
  end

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

  defp now_ms, do: System.os_time(:millisecond)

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
