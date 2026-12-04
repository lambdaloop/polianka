defmodule Polianka.Migrate.Export do
  @moduledoc """
  Window phase 5: every topic leaves the hub as its own directory, verified, or nothing moves at all.

  A snapshot of the hub store (`EventStore.snapshot/3`, the pre-flip backup too) and of the live `runtime.db` are
  taken once. Each topic is exported from the snapshot into a staging directory (up to 4 at a time, inside the
  time budget): `topic.db` (`Topic.Export`), `runtime.db` (`RuntimeRows`), the sessions' state rows from the
  hub's `edge_state.db` into the topic's own (`TopicNode.HubSessions`), hardlinked blobs, then verified
  (`Topic.Export.Verify`). Only when every topic passed are the staging directories renamed to
  `<topics dir>/<id>` and the pending `_cmd:<edge>` commands re-enqueued in the hub inbox with their original ids.
  Run dirs and worktrees are not touched and no path is rewritten.

  `cleanup/2` undoes a run: re-enqueued commands are answered `superseded`, and a topic dir is deleted only if its
  `export.json` carries this epoch (a directory of anything else is never removed).

  Options: `store`, `epoch`, `topics_dir`, `data_dir`, `blobs_dir`, `work_dir`, `budget_ms`, `parallel`, `live`,
  `edge_state_db` (default `<data_dir>/edge_state.db`).
  """
  alias Polianka.EventStore
  alias Polianka.Migrate.{Fault, Preflight, RuntimeRows}
  alias Polianka.Persist.Raw
  alias Polianka.Topic.Export, as: TopicExport
  alias Polianka.Topic.Export.Verify
  alias Polianka.TopicLink.Inbox
  alias Polianka.TopicNode.HubSessions

  @doc "The option map every data-plane phase takes, from a `Window` context (the `preflight` options carry the dirs)."
  def opts(ctx) do
    pf = ctx.o[:preflight] || []
    data = ctx.o[:data_dir] || pf[:data_dir] || Polianka.Config.get(:data_dir)

    %{
      store: ctx.store,
      live: ctx.live,
      epoch: ctx.epoch,
      data_dir: data,
      topics_dir: Preflight.topics_dir(Keyword.merge(pf, data_dir: data)),
      blobs_dir: ctx.o[:blobs_dir] || Path.join(data, "blobs"),
      work_dir: ctx.o[:work_dir] || Path.join([data, "migration", to_string(ctx.epoch)]),
      budget_ms: ctx.o[:time_budget_ms] || 2_700_000,
      parallel: ctx.o[:parallel] || 4,
      node_bin: ctx.o[:node_bin] || pf[:node_bin],
      smoke_fun: ctx.o[:smoke_fun],
      node_fun: ctx.o[:node_fun],
      host: ctx.o[:host],
      poll_ms: ctx.o[:poll_ms] || 500,
      stop_ms: ctx.o[:stop_ms] || 120_000,
      ack_ms: ctx.o[:ack_ms] || 30_000
    }
  end

  @doc "Export `topics`. `{:ok, %{id => export entry}}` or `{:error, reason}` (everything already undone)."
  def run(o, topics) do
    deadline = System.monotonic_time(:millisecond) + (o[:budget_ms] || 2_700_000)
    stage = Path.join(o.work_dir, "stage")
    remove(o, topics, false)
    File.mkdir_p!(stage)

    with {:ok, snap} <- snapshot(o, "core.snapshot.db", &EventStore.snapshot(o.store, &1, 600_000)),
         {:ok, rt} <- snapshot(o, "runtime.snapshot.db", &live_snapshot(o, &1)),
         scan = RuntimeRows.scan(rt, topics),
         :ok <- assigned(scan, o),
         {:ok, entries} <- stage(o, topics, snap, scan, stage, deadline),
         :ok <- place(o, topics, stage) do
      File.rm_rf(stage)
      enqueue(o, topics, entries)
    else
      {:error, _} = e ->
        cleanup(o, topics)
        e
    end
  end

  @doc "Undo what `run/2` left: supersede re-enqueued commands, delete this epoch's topic dirs and staging."
  def cleanup(o, topics), do: remove(o, topics, true)

  # a rerun removes the same dirs but keeps the re-enqueued commands pending (importing again adds nothing)
  defp remove(o, topics, supersede?) do
    for t <- topics, dir = Path.join(o.topics_dir, t), ours?(dir, o.epoch) do
      if supersede?, do: for(rec <- pending(dir), do: Inbox.result(o.store, t, rec["id"], "superseded", nil))
      File.rm_rf!(dir)
    end

    File.rm_rf(Path.join(o.work_dir, "stage"))
    :ok
  end

  @doc "Is `dir` a topic dir this window's export wrote?"
  def ours?(dir, epoch) do
    with {:ok, text} <- File.read(Path.join(dir, "export.json")),
         {:ok, %{"epoch" => ^epoch}} <- JSON.decode(text) do
      true
    else
      _ -> false
    end
  end

  defp live_snapshot(o, dest), do: o.live.runtime_snapshot(dest)

  defp snapshot(o, name, fun) do
    dest = Path.join(o.work_dir, name)
    File.rm(dest)

    case fun.(dest) do
      {:ok, _} -> {:ok, dest}
      :ok -> {:ok, dest}
      {:error, e} -> {:error, {:snapshot, name, e}}
    end
  end

  defp assigned(%{unassigned: []}, _o), do: :ok

  defp assigned(%{unassigned: sids}, o) do
    Raw.write_atomic!(:export, Path.join(o.work_dir, "unassigned.json"), JSON.encode!(sids))
    {:error, {:unassigned_rows, sids}}
  end

  defp stage(o, topics, snap, scan, stage, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 1)

    results =
      topics
      |> Task.async_stream(&one(o, &1, snap, scan, stage),
        max_concurrency: o[:parallel] || 4,
        timeout: left,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(topics)

    case for({{:ok, {:ok, e}}, t} <- results, do: {t, e}) do
      ok when length(ok) == length(topics) -> {:ok, Map.new(ok)}
      _ -> {:error, {:export_failed, for({r, t} <- results, failed?(r), do: {t, reason(r)})}}
    end
  end

  defp failed?({:ok, {:ok, _}}), do: false
  defp failed?(_), do: true
  defp reason({:ok, {:error, e}}), do: e
  defp reason({:exit, :timeout}), do: :time_budget
  defp reason(other), do: other

  defp one(o, id, snap, scan, stage) do
    out = Path.join(stage, id)

    with :ok <- Fault.hit("topic:export:#{id}"),
         {:ok, %{topics: [entry]}} <-
           TopicExport.run(snap, out, topics: [id], blobs_dir: o.blobs_dir, epoch: o.epoch),
         %{ok?: true} <- Verify.run(out, topic: id),
         {:ok, rows} <- RuntimeRows.write(scan.topics[id], Path.join([out, "topics", id])),
         {:ok, n} <- session_state(o, scan.topics[id], Path.join([out, "topics", id])) do
      {:ok, Map.put(entry, "runtime", Map.put(rows, :session_state, n))}
    else
      %{ok?: false, failures: f} -> {:error, {:verify, f}}
      {:error, _} = e -> e
    end
  end

  # the topic's sessions' state rows (jcode session id, harness epoch and seq) go with it, so its node attaches the
  # hub-era jcode sessions instead of starting fresh ones (universal-fish, 12-04)
  defp session_state(o, %{pairs: pairs}, dir) do
    sids = for {"s:" <> sid, _} <- pairs, do: sid

    case HubSessions.rows(o[:edge_state_db] || Path.join(o.data_dir, "edge_state.db"), sids) do
      {:ok, []} -> {:ok, 0}
      {:ok, rows} -> HubSessions.seed(rows, dir)
      {:error, e} -> {:error, {:session_state, e}}
    end
  end

  defp session_state(_o, _scan, _dir), do: {:ok, 0}

  defp place(o, topics, stage) do
    File.mkdir_p!(o.topics_dir)

    Enum.reduce_while(topics, :ok, fn id, :ok ->
      dst = Path.join(o.topics_dir, id)
      src = Path.join([stage, id, "topics", id])

      if File.exists?(dst) and not ours?(dst, o.epoch),
        do: {:halt, {:error, {:topic_dir_exists, dst}}},
        else: move(src, Path.join([stage, id, "export.json"]), dst)
    end)
  end

  defp move(src, manifest, dst) do
    File.rm_rf!(dst)

    with :ok <- Raw.rename(:export, src, dst),
         :ok <- Raw.rename(:export, manifest, Path.join(dst, "export.json")) do
      {:cont, :ok}
    else
      {:error, e} -> {:halt, {:error, {:place, dst, e}}}
    end
  end

  defp enqueue(o, topics, entries) do
    Enum.reduce_while(topics, {:ok, entries}, fn t, acc ->
      case Inbox.import_pending(o.store, t, pending(Path.join(o.topics_dir, t))) do
        {:ok, _} ->
          {:cont, acc}

        {:error, e} ->
          cleanup(o, topics)
          {:halt, {:error, {:inbox, t, e}}}
      end
    end)
  end

  defp pending(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "pending_cmds.json")),
         {:ok, list} when is_list(list) <- JSON.decode(text) do
      list
    else
      _ -> []
    end
  end
end
