defmodule Polianka.Jcode.CgroupMove do
  @moduledoc """
  Moves the daemons started before the per-daemon cgroup change (ed6a8b1) out of
  the node's unit cgroup and into their own leaf, the leaf new launches use
  (`Polianka.Jcode.Daemon.cgroup_target/3`). Nothing is signalled, restarted or
  killed: only cgroup membership changes.

  A process belongs to the daemon named in its `JCODE_RUNTIME_DIR` when its `POLIANKA_EDGE`
  is this edge, or else to the daemon whose pid file names it, or else to the nearest
  ancestor that has one. Members with no daemon ancestor stay where they are and are listed as `left`.

  Before the writes of a round, the planned pids go into `<run>/cgroup-move.json`
  with their start times and source cgroup, so `rollback/2` can put them back.
  Each pid is checked again (start time and daemon marker) right before its
  write, so a reused pid is never moved.
  """

  alias Polianka.Persist.Raw

  require Logger
  alias Polianka.Jcode.Daemon

  @manifest "cgroup-move.json"
  @max_rounds 5

  @doc """
  Plans the moves: `{:ok, %{entries: [...], left: [...]}}` or
  `{:error, :no_unified_cgroup}`.

  Options: `:run` (only this run dir, for a canary), `:root` (run dir prefix,
  default `"/"`), `:edge` (default `Daemon.edge_id/0`), `:self_cgroup` (text of
  this node's `/proc/self/cgroup`), `:cgroup_root` (default `"/sys/fs/cgroup"`),
  `:procs` (a `pid => info` map instead of `/proc`, for tests).
  """
  def plan(opts \\ []) do
    with {:ok, ctx} <- ctx(opts), {:ok, s} <- scan(ctx), do: {:ok, Map.take(s, [:entries, :left])}
  end

  @doc """
  Moves the planned processes run by run. Returns totals, per-run counts and the
  `left` list. Options as for `plan/1`, plus `:lookup` (a pid to info function,
  used for the identity check before each write).
  """
  def move(opts \\ []) do
    with {:ok, ctx} <- ctx(opts), {:ok, %{entries: es, left: left}} <- scan(ctx) do
      runs = es |> Enum.map(& &1.run) |> Enum.uniq()
      per_run = Map.new(runs, fn run -> {run, move_run(run, ctx)} end)
      Logger.info("cgroup move: #{length(left)} processes left in the node's unit")
      {:ok, summarize(per_run, left)}
    end
  end

  @doc """
  Puts back the processes recorded for `run`: each live pid whose start time still
  matches goes to its recorded source cgroup. Removes the manifest when nothing was
  refused. Options: `:cgroup_root`, `:lookup` or `:procs` (see `move/1`).
  """
  def rollback(run, opts \\ []) do
    root = opts[:cgroup_root] || "/sys/fs/cgroup"
    lookup = opts[:lookup] || lookup_fun(opts[:procs])

    res =
      run
      |> read_manifest()
      |> Map.values()
      |> Enum.reduce(
        %{restored: 0, gone: 0, skipped: 0, refused: 0, restored_pids: []},
        &restore_one(&1, &2, lookup, root)
      )

    {pids, res} = Map.pop(res, :restored_pids)
    finish_rollback(run, res, pids)
    {:ok, res}
  end

  # ---- context and scan ----

  defp ctx(opts) do
    txt = opts[:self_cgroup] || read_self()

    case own_rel(txt) do
      nil ->
        {:error, :no_unified_cgroup}

      hub_rel ->
        {:ok,
         %{
           root: Path.expand(opts[:root] || "/"),
           run: opts[:run] && Path.expand(opts[:run]),
           edge: opts[:edge] || Daemon.edge_id(),
           self: txt,
           hub_rel: hub_rel,
           cgroup_root: opts[:cgroup_root] || "/sys/fs/cgroup",
           procs: opts[:procs],
           lookup: opts[:lookup] || lookup_fun(opts[:procs])
         }}
    end
  end

  defp read_self do
    case File.read("/proc/self/cgroup") do
      {:ok, txt} -> txt
      _ -> ""
    end
  end

  defp scan(ctx) do
    procs = all_procs(ctx)
    roots = pid_roots(procs, ctx)
    get = &Map.get(procs, &1)
    members = for {pid, i} <- procs, i.cgroup == ctx.hub_rel, do: {pid, i}

    {entries, left} =
      Enum.reduce(members, {[], []}, fn {pid, i}, {es, ls} ->
        case owner(pid, get, roots, ctx, 0) do
          nil ->
            {es, [%{pid: pid, kind: kind(i)} | ls]}

          run ->
            if ctx.run == nil or run == ctx.run,
              do: {[entry(pid, i, run, ctx) | es], ls},
              else: {es, ls}
        end
      end)

    {:ok, %{entries: Enum.sort_by(entries, & &1.pid), left: Enum.sort_by(left, & &1.pid), roots: roots}}
  end

  defp entry(pid, i, run, ctx) do
    %{
      pid: pid,
      run: run,
      start: i.start,
      kind: kind(i),
      from: Path.join(ctx.cgroup_root, ctx.hub_rel),
      to: Daemon.cgroup_target(run, ctx.self, ctx.cgroup_root)
    }
  end

  defp all_procs(%{procs: procs}) when is_map(procs), do: procs

  defp all_procs(_ctx) do
    for pid <- proc_pids(), i <- [info(pid)], i != nil, into: %{}, do: {pid, i}
  end

  # The daemon a process belongs to: its own marker, then the daemon's pid file
  # (the launching shell keeps its pid through exec), then the nearest ancestor
  # with one. Depth-capped so a loop in ppid data cannot hang the scan.
  defp owner(pid, get, roots, ctx, depth) when depth <= 64 do
    case get.(pid) do
      nil -> nil
      i -> run_of(i.env, ctx) || Map.get(roots, pid) || owner(i.ppid, get, roots, ctx, depth + 1)
    end
  end

  defp owner(_pid, _get, _roots, _ctx, _depth), do: nil

  # the pid each known run wrote to its pid file, when that process is still alive
  defp pid_roots(procs, ctx) do
    procs
    |> Map.values()
    |> Enum.map(&run_of(&1.env, ctx))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn run, acc ->
      with {:ok, txt} <- File.read(Daemon.paths(run).pid),
           pid = String.trim(txt),
           true <- Map.has_key?(procs, pid) do
        Map.put(acc, pid, run)
      else
        _ -> acc
      end
    end)
  end

  defp run_of(env, ctx) do
    run =
      Enum.find_value(env, fn
        "JCODE_RUNTIME_DIR=" <> r -> r
        _ -> nil
      end)

    edge =
      Enum.find_value(env, fn
        "POLIANKA_EDGE=" <> e -> e
        _ -> nil
      end)

    if run != nil and edge == ctx.edge and inside?(run, ctx.root), do: run
  end

  defp inside?(_run, "/"), do: true

  defp inside?(run, root) do
    p = Path.expand(run)
    p == root or String.starts_with?(p, root <> "/")
  end

  defp kind(%{comm: "bwrap"}), do: "bwrap"
  defp kind(%{comm: comm}) when comm in ["sh", "bash", "dash"], do: "sh"
  defp kind(%{comm: "jcode" <> _}), do: "jcode"
  defp kind(_), do: "other"

  # ---- moving ----

  defp move_run(run, ctx) do
    acc = %{
      manifest: read_manifest(run),
      seen: MapSet.new(),
      moved: 0,
      gone: 0,
      refused: 0,
      skipped: 0,
      already: 0
    }

    acc = rounds(run, ctx, acc, 1)
    counts = Map.take(acc, [:moved, :gone, :refused, :skipped, :already])

    Logger.info(
      "cgroup move #{run}: moved #{counts.moved}, gone #{counts.gone}, refused #{counts.refused}, " <>
        "skipped #{counts.skipped}, already #{counts.already}"
    )

    counts
  end

  defp rounds(_run, _ctx, acc, round) when round > @max_rounds, do: acc

  defp rounds(run, ctx, acc, round) do
    {:ok, %{entries: es, roots: roots}} = scan(ctx)
    pending = Enum.filter(es, &(&1.run == run and not MapSet.member?(acc.seen, &1.pid)))
    {done, new} = Enum.split_with(pending, &moved_before?(acc.manifest, &1))
    seen = Enum.reduce(done, acc.seen, &MapSet.put(&2, &1.pid))
    acc = %{acc | seen: seen, already: acc.already + length(done)}

    case new do
      [] -> acc
      _ -> rounds(run, ctx, round_writes(run, new, ctx, roots, acc), round + 1)
    end
  end

  defp round_writes(run, new, ctx, roots, acc) do
    acc = %{acc | seen: Enum.reduce(new, acc.seen, &MapSet.put(&2, &1.pid))}
    manifest = Enum.reduce(new, acc.manifest, &Map.put(&2, &1.pid, record(&1, "planned")))

    # the plan is on disk before the first write of the round; nothing moves without it
    with :ok <- leaf_ready(hd(new).to),
         :ok <- write_manifest(run, manifest) do
      acc = Enum.reduce(new, %{acc | manifest: manifest}, &move_one(&1, &2, run, roots, ctx))

      case write_manifest(run, acc.manifest) do
        :ok ->
          acc

        {:error, reason} ->
          Logger.warning("cgroup move #{run}: manifest update failed (#{inspect(reason)})")
          acc
      end
    else
      {:error, reason} ->
        Logger.warning("cgroup move #{run}: #{inspect(reason)}, #{length(new)} processes stay in the node's cgroup")

        %{acc | refused: acc.refused + length(new)}
    end
  end

  defp leaf_ready(nil), do: {:error, :no_user_manager_cgroup}
  defp leaf_ready(to), do: File.mkdir_p(to)

  defp move_one(e, acc, run, roots, ctx) do
    case ctx.lookup.(e.pid) do
      nil ->
        bump(acc, :gone)

      %{start: start} ->
        cond do
          start != e.start -> bump(acc, :skipped)
          owner(e.pid, ctx.lookup, roots, ctx, 0) != run -> bump(acc, :skipped)
          true -> write_pid(e, acc)
        end
    end
  end

  defp write_pid(e, acc) do
    case Raw.write(:kernel, Path.join(e.to, "cgroup.procs"), e.pid) do
      :ok ->
        acc = bump(acc, :moved)
        %{acc | manifest: Map.update!(acc.manifest, e.pid, &Map.put(&1, "state", "moved"))}

      {:error, r} when r in [:esrch, :enoent] ->
        bump(acc, :gone)

      {:error, r} ->
        Logger.warning("cgroup move: pid #{e.pid} stays in the node's cgroup (#{inspect(r)})")
        bump(acc, :refused)
    end
  end

  defp summarize(per_run, left) do
    zero = %{moved: 0, gone: 0, refused: 0, skipped: 0, already: 0}
    totals = Enum.reduce(Map.values(per_run), zero, &Map.merge(&2, &1, fn _k, a, b -> a + b end))
    Map.merge(totals, %{runs: per_run, left: left})
  end

  # ---- rollback ----

  defp restore_one(e, acc, lookup, root) do
    case lookup.(e["pid"]) do
      nil ->
        bump(acc, :gone)

      %{start: start} = i ->
        in_leaf? = i.cgroup == "/" <> Path.relative_to(e["to"], root)

        cond do
          start != e["start"] -> bump(acc, :skipped)
          e["state"] != "moved" and not in_leaf? -> bump(acc, :skipped)
          true -> put_back(e, acc)
        end
    end
  end

  # A rollback that was refused for some pids keeps its manifest, but the pids it did
  # put back must leave it: a later move would otherwise count them as already moved.
  defp finish_rollback(run, %{refused: 0}, _pids), do: File.rm(Path.join(run, @manifest))

  defp finish_rollback(run, _res, pids) do
    write_manifest(run, run |> read_manifest() |> Map.drop(pids))
  end

  defp put_back(e, acc) do
    case Raw.write(:kernel, Path.join(e["from"], "cgroup.procs"), e["pid"]) do
      :ok ->
        acc |> bump(:restored) |> Map.update!(:restored_pids, &[e["pid"] | &1])

      {:error, r} ->
        Logger.warning("cgroup rollback: pid #{e["pid"]} not put back (#{inspect(r)})")
        bump(acc, :refused)
    end
  end

  # ---- manifest ----

  defp record(e, state) do
    %{"pid" => e.pid, "start" => e.start, "from" => e.from, "to" => e.to, "state" => state}
  end

  defp moved_before?(manifest, e) do
    case Map.get(manifest, e.pid) do
      %{"state" => "moved", "start" => start} -> start == e.start
      _ -> false
    end
  end

  defp read_manifest(run) do
    with {:ok, bin} <- File.read(Path.join(run, @manifest)),
         {:ok, %{"entries" => es}} <- JSON.decode(bin) do
      Map.new(es, &{&1["pid"], &1})
    else
      _ -> %{}
    end
  end

  defp write_manifest(run, manifest) do
    body = %{
      "schema" => "polianka.cgroup_move/1",
      "run" => run,
      "entries" => Map.values(manifest)
    }

    Raw.write_atomic(:manifest, Path.join(run, @manifest), JSON.encode!(body) <> "\n")
  end

  # ---- /proc and helpers ----

  defp lookup_fun(nil), do: &info/1
  defp lookup_fun(procs) when is_map(procs), do: &Map.get(procs, &1)

  defp bump(acc, key), do: Map.update!(acc, key, &(&1 + 1))

  defp proc_pids do
    case File.ls("/proc") do
      {:ok, names} -> Enum.filter(names, &String.match?(&1, ~r/^\d+$/))
      _ -> []
    end
  end

  defp info(pid) do
    base = Path.join("/proc", pid)

    with {:ok, stat} <- File.read(Path.join(base, "stat")),
         [_, comm, post] <- Regex.run(~r/^\d+ \((.*)\) (.*)$/s, stat),
         fields = String.split(post),
         true <- length(fields) > 19 do
      %{
        comm: comm,
        ppid: Enum.at(fields, 1),
        start: Enum.at(fields, 19),
        env: environ(base),
        cgroup: cgroup_rel(base)
      }
    else
      _ -> nil
    end
  end

  defp environ(base) do
    case File.read(Path.join(base, "environ")) do
      {:ok, env} -> String.split(env, <<0>>, trim: true)
      _ -> []
    end
  end

  defp cgroup_rel(base) do
    case File.read(Path.join(base, "cgroup")) do
      {:ok, txt} -> own_rel(txt)
      _ -> nil
    end
  end

  # the "0::" line of a cgroup v2 file: the path of the cgroup
  defp own_rel(txt) do
    Enum.find_value(String.split(txt, "\n"), fn
      "0::" <> path -> String.trim(path)
      _ -> nil
    end)
  end
end
