defmodule Polianka.Compaction do
  @moduledoc """
  Periodic storage compaction (spec 22). Every `:every_ms` it plans the superseded rows
  (`Polianka.EventStore.Compact.plan/4`) on a read connection in a task. The `:compaction` flag is on
  by default (guards: covered by an exported segment, below the topic checkpoint, newest row per key
  kept). With it off (operator rollback `Flags.set(:compaction, "core", false)`) it only logs what it
  would delete. With it on, it deletes the rows through the writer in batches of 500, re-encodes old
  rows when :payload_zstd is on, then returns the freed pages in bounded `incremental_vacuum` steps.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:o]
    defstruct [:o, task: nil]
  end

  alias Polianka.{EventStore, Flags}
  alias Polianka.EventStore.{Compact, Reencode}
  require Logger

  @every 6 * 3_600_000
  @flag_topic "core"
  @max_batches 200
  @vacuum_pages 2_000
  @max_vacuum_steps 500

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    Process.send_after(self(), :tick, Keyword.get(opts, :first_ms, 600_000))
    {:ok, %State{o: opts}}
  end

  @impl true
  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, st.o[:every_ms] || @every)
    if st.task, do: {:noreply, st}, else: {:noreply, %{st | task: start(st)}}
  end

  def handle_info({ref, res}, %{task: %{ref: ref}} = st) do
    Process.demonitor(ref, [:flush])
    Logger.info("compaction #{inspect(res)}")
    {:noreply, %{st | task: nil}}
  end

  def handle_info({:DOWN, _, _, _, reason}, st) do
    Logger.warning("compaction failed: #{inspect(reason)}")
    {:noreply, %{st | task: nil}}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp start(st) do
    o = st.o
    store = o[:store] || EventStore
    dir = o[:segments_dir] || Polianka.Config.get(:segments_dir)
    Task.Supervisor.async_nolink(Polianka.Tasks, fn -> run(store, dir, Flags.on?(@flag_topic, :compaction)) end)
  end

  @doc "One pass. `apply?` false only counts. `%{dry_run, candidates, deleted}`."
  def run(store, dir, apply?) do
    read = fn sql, params -> EventStore.pool_read(store, sql, params, 60_000) end
    ctx = %{store: store, read: read, cov: Compact.covered(dir), apply?: apply?}
    acc = pass(ctx, %{dry_run: not apply?, candidates: 0, deleted: 0}, 0, 0)
    reencoded = if(apply?, do: reencode(store, read, 0, 0), else: 0)
    if apply? and acc.deleted + reencoded > 0, do: vacuum(store, read, 0)
    Map.put(acc, :reencoded, reencoded)
  end

  # return freed pages to the OS in bounded writer calls (a no-op unless auto_vacuum is incremental,
  # see `mix polianka.vacuum`), so one pass never holds the single writer for the whole file
  defp vacuum(_store, _read, @max_vacuum_steps), do: :ok

  defp vacuum(store, read, n) do
    with {:ok, [[free]]} when free > 0 <- read.("PRAGMA freelist_count", []),
         {:ok, _} <- EventStore.incremental_vacuum(store, @vacuum_pages) do
      vacuum(store, read, n + 1)
    else
      _ -> :ok
    end
  end

  @doc "Compress old plain rows of topics with :payload_zstd on, batch by batch. Returns the row count."
  def reencode(store, read, after_rowid, total) do
    case Reencode.plan(read, after_rowid) do
      {:ok, _ids, nil} ->
        total

      {:ok, ids, last} ->
        n = with [_ | _] <- ids, {:ok, n} <- EventStore.reencode(store, ids), do: n, else: (_ -> 0)
        reencode(store, read, last, total + n)

      _ ->
        total
    end
  end

  defp pass(_ctx, acc, _after, @max_batches), do: acc

  defp pass(ctx, acc, after_rowid, n) do
    case Compact.plan(ctx.read, ctx.cov, after_rowid) do
      {:ok, [_ | _] = ids} ->
        acc = %{acc | candidates: acc.candidates + length(ids)}
        acc = if ctx.apply?, do: delete(ctx.store, ids, acc), else: acc
        pass(ctx, acc, List.last(ids), n + 1)

      _ ->
        acc
    end
  end

  defp delete(store, ids, acc) do
    case EventStore.delete_superseded(store, ids) do
      {:ok, k} -> %{acc | deleted: acc.deleted + k}
      _ -> acc
    end
  end
end
