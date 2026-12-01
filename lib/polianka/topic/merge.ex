defmodule Polianka.Topic.Merge do
  @moduledoc """
  Merge topic B (`from`) into topic A (`into`) by copying B's events into A's stream, and undo it.

  Order: backup of the whole event store, `topic.merged` phase `begun` on B (records A's seq, so an interrupted merge
  resumes), the copy in pages, `topic.merged` phase `done` on B. Copied events keep their time, class, node and
  payload, get a new id and seq, have `payload.topic` rewritten to A and carry `payload.merged_from`
  (`topic`, `seq`, `id`). Not copied: B's identity (`topic.*` events), its watches (`watch.*`: they stay on B, paused
  while B is archived) and its manager session's events. Archiving B is the caller's step (web layer).

  Undo appends `topic.unmerged` to both topics and records B in A's `unmerged:<A>` checkpoint; A's projection is then
  rebuilt from its whole stream skipping events whose `merged_from.topic` is B (`Polianka.Topic.Restore`). The copied
  events stay in the stream, so merging the same pair again is refused.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.Topic
  alias Polianka.Topic.Restore

  @page 500
  @t 120_000
  @skip_prefix ["topic.", "watch."]

  @doc "Merge `from` into `into`. `ctx` has actor and via. `{:ok, %{copied, backup, resumed}}` or `{:error, reason}`."
  def run(into, from, ctx \\ %{}) do
    store = Topic.store_name()

    with {:ok, state} <- state(store, from, into),
         :ok <- fresh(state),
         {:ok, backup} <- backup(store, from, into, state),
         {:ok, a_seq} <- begin(store, into, from, state, backup, ctx),
         {:ok, copied} <- copy(store, into, from, a_seq, manager(store, from)),
         :ok <- finish(from, into, copied, backup, ctx) do
      {:ok, %{"copied" => copied, "backup" => backup, "resumed" => state.begun != nil}}
    end
  end

  @doc "Undo a finished merge: B's copies leave A's projection, both topics get `topic.unmerged`."
  def undo(into, from, ctx \\ %{}) do
    store = Topic.store_name()

    with {:ok, state} <- state(store, from, into),
         :ok <- if(state.done != nil and not state.undone, do: :ok, else: {:error, :not_merged}),
         :ok <- mark_unmerged(into, from),
         :ok <- append(into, {into, from}, "topic.unmerged", ctx, "topic #{from} unmerged from #{into}"),
         :ok <- append(from, {into, from}, "topic.unmerged", ctx, "topic #{from} unmerged from #{into}"),
         :ok <- Topic.rebuild(into) do
      {:ok, %{"topic" => from, "into" => into}}
    end
  end

  @doc "Where the pair stands from B's marker events: `begun`/`done` payloads (or nil) and `undone`."
  def state(store, from, into) do
    with {:ok, evs} <- Reader.of_type(store, from, "topic.merged", 20),
         {:ok, un} <- Reader.of_type(store, from, "topic.unmerged", 20) do
      mine = Enum.filter(evs, &(&1["payload"]["into"] == into))
      undone = Enum.any?(un, &(&1["payload"]["into"] == into))
      phase = fn p -> Enum.find(Enum.reverse(mine), &(&1["payload"]["phase"] == p)) end
      done = phase.("done")
      begun = phase.("begun")

      {:ok, %{begun: begun, done: done, undone: undone}}
    end
  end

  defp fresh(%{undone: true}), do: {:error, :already_merged_and_undone}
  defp fresh(%{done: %{}}), do: {:error, :already_merged}
  defp fresh(_), do: :ok

  # ---- steps

  defp backup(_store, _from, _into, %{begun: %{"payload" => %{"backup" => b}}}) when is_binary(b), do: {:ok, b}

  defp backup(store, from, into, _state) do
    dir = Path.join(Polianka.Config.get(:data_dir) || System.tmp_dir!(), "backups/topic-ops")
    stamp = DateTime.utc_now() |> Calendar.strftime("%Y%m%dT%H%M%S")
    dest = Path.join(dir, "#{stamp}-merge-#{from}-into-#{into}-#{System.unique_integer([:positive])}.db")

    with :ok <- File.mkdir_p(dir),
         {:ok, _} <- EventStore.snapshot(store, dest, @t * 5) do
      {:ok, dest}
    else
      {:error, why} -> {:error, {:backup_failed, why}}
    end
  end

  defp begin(_store, _into, _from, %{begun: %{"payload" => %{"a_seq" => a}}}, _backup, _ctx) when is_integer(a),
    do: {:ok, a}

  defp begin(store, into, from, _state, backup, ctx) do
    a_seq = Reader.last_seq(store, into)
    extra = %{"phase" => "begun", "a_seq" => a_seq, "backup" => backup}

    with :ok <- append(from, {into, from}, "topic.merged", ctx, "merge into #{into} begun", extra) do
      {:ok, a_seq}
    end
  end

  defp finish(from, into, copied, backup, ctx) do
    extra = %{"phase" => "done", "copied" => copied, "backup" => backup}
    append(from, {into, from}, "topic.merged", ctx, "merged into #{into}", extra)
  end

  defp copy(store, into, from, a_seq, manager) do
    with {:ok, done_seq} <- resume_point(store, into, from, a_seq) do
      copy_pages(store, into, from, done_seq, manager, 0)
    end
  end

  defp copy_pages(store, into, from, after_seq, manager, n) do
    with {:ok, evs} <- Reader.read(store, from, after_seq, @page) do
      if evs == [] do
        {:ok, n}
      else
        batch = for e <- evs, copy?(e, manager), do: copy_attrs(e, into, from)

        with :ok <- append_batch(into, batch) do
          copy_pages(store, into, from, List.last(evs)["seq"], manager, n + length(batch))
        end
      end
    end
  end

  defp append_batch(_into, []), do: :ok

  defp append_batch(into, batch) do
    with {:ok, _} <- Topic.import(into, batch, @t), do: :ok
  end

  # An interrupted merge resumes after the last of B's events already present in A's tail.
  defp resume_point(store, into, from, a_seq), do: scan_tail(store, into, from, a_seq, 0)

  defp scan_tail(store, into, from, after_seq, best) do
    with {:ok, evs} <- Reader.read(store, into, after_seq, 1_000) do
      case evs do
        [] ->
          {:ok, best}

        _ ->
          seqs = for %{"payload" => %{"merged_from" => %{"topic" => ^from, "seq" => s}}} <- evs, do: s
          scan_tail(store, into, from, List.last(evs)["seq"], Enum.max([best | seqs]))
      end
    end
  end

  defp copy?(%{"type" => t, "node" => node}, manager),
    do: not Enum.any?(@skip_prefix, &String.starts_with?(t, &1)) and (manager == nil or node != manager)

  defp copy_attrs(e, into, from) do
    payload =
      e["payload"]
      |> rewrite(from, into)
      |> Map.put("merged_from", %{"topic" => from, "seq" => e["seq"], "id" => e["id"]})

    %{
      "type" => e["type"],
      "node" => e["node"],
      "gen" => e["gen"],
      "ts" => e["ts"],
      "class" => e["class"],
      "takeaway" => e["takeaway"],
      "v" => e["v"],
      "payload" => payload
    }
  end

  @doc "Deep-rewrite string values under a `topic` key from `from` to `into`."
  def rewrite(%{} = m, from, into),
    do: Map.new(m, fn {k, v} -> {k, if(k == "topic" and v == from, do: into, else: rewrite(v, from, into))} end)

  def rewrite(l, from, into) when is_list(l), do: Enum.map(l, &rewrite(&1, from, into))
  def rewrite(v, _from, _into), do: v

  defp manager(store, from) do
    case Reader.of_type(store, from, "topic.hello", 1) do
      {:ok, [%{"payload" => %{"topic" => %{"root_session" => sid}}} | _]} -> sid
      _ -> nil
    end
  end

  defp mark_unmerged(into, from) do
    {store, name, key} = {Topic.store(), Topic.store_name(), Restore.unmerged_key(into)}

    old =
      case store.checkpoint_get(name, key) do
        {_, l} when is_list(l) -> l
        _ -> []
      end

    case store.checkpoint_put(name, key, 0, Enum.uniq(old ++ [from])) do
      :ok -> :ok
      other -> {:error, {:checkpoint, other}}
    end
  end

  defp append(tid, {into, from}, type, ctx, takeaway, extra \\ %{}) do
    payload =
      Map.merge(
        %{"topic" => tid, "into" => into, "from" => from, "actor" => ctx[:actor], "via" => ctx[:via]},
        extra
      )

    case Topic.append(tid, [%{"type" => type, "takeaway" => takeaway, "payload" => payload}], @t) do
      {:ok, _} -> :ok
      other -> {:error, other}
    end
  end
end
