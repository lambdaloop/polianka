defmodule Polianka.Jcode.Builds do
  @moduledoc """
  Which jcode build each live session runs, for the `relaunch_stale` action and the `builds` row of health.

  A build label is the version directory of a jcode binary (`.../versions/<label>/jcode`). A session's
  launched build is the id its daemon recorded in `bridge.bin` (`Daemon.launched_bin_id/1`). The edge
  runtime probes the sessions in a task and keeps the snapshot; health reads it from `:persistent_term`.
  """

  alias Polianka.Jcode.Daemon

  @key {__MODULE__, :snapshot}
  @max_hops 40

  @doc "Build label of a jcode binary: `<label>` for `.../versions/<label>/jcode`, else \"unknown\"."
  def label(bin) when is_binary(bin) do
    case realpath(bin) do
      p when is_binary(p) ->
        dir = Path.dirname(p)

        if Path.basename(p) == "jcode" and Path.basename(Path.dirname(dir)) == "versions",
          do: Path.basename(dir),
          else: "unknown"

      _ ->
        "unknown"
    end
  end

  def label(_), do: "unknown"

  @doc ":current or :stale from a session's launched build id and the current one; :unknown without a record."
  def classify(launched, current) when is_binary(launched) and is_binary(current),
    do: if(launched == current, do: :current, else: :stale)

  def classify(_, _), do: :unknown

  @doc "Label of the sibling build (versions/*/jcode) whose binary matches a recorded build id, else \"unknown\"."
  def old_label(launched, current_bin) when is_binary(launched) do
    with dir when is_binary(dir) <- versions_dir(current_bin),
         {:ok, names} <- File.ls(dir),
         name when is_binary(name) <-
           Enum.find(
             Enum.sort(names),
             &(Daemon.bin_id(Path.join([dir, &1, "jcode"])) == launched)
           ) do
      name
    else
      _ -> "unknown"
    end
  end

  def old_label(_, _), do: "unknown"

  @doc """
  Plan rows for the live sessions. Each probe is a map with `:id`, `:role`, `:run`, `:launched` (the build id
  the daemon recorded), `:busy` (a turn, ask or background task runs), `:kids` (child processes in the run dir)
  and `:swarm` (a live swarm helper). Only stale sessions get kids and swarm checked.
  """
  def rows(probes, current_bin, current_id) do
    cur = label(current_bin)

    Enum.map(probes, fn p ->
      state = classify(p.launched, current_id)
      peers = Enum.filter(probes, &(&1.run == p.run and &1.id != p.id))

      %{
        "session" => p.id,
        "role" => p.role,
        "run" => p.run,
        "launched" => launched_label(state, p, cur, current_bin),
        "current" => cur,
        "state" => Atom.to_string(state),
        "action" => action(state, p, peers)
      }
    end)
  end

  defp kid_hint(cmd) when is_binary(cmd) and cmd != "",
    do: " (" <> String.slice(cmd, 0, 60) <> ")"

  defp kid_hint(_), do: ""

  # an idle code kernel (ipython kernel and its uv wrapper) is not work to protect: every session that ran
  # code keeps one for good, and the session relaunch only loses its variables (noted for the model by
  # Daemon.note_lost). Anything else (a background job, a server, a training run) still blocks the relaunch.
  @kernel ~r{/jcode/ipython/|ipykernel|uv run --no-project}

  @doc "The child processes of a run dir that must finish before a relaunch: `Daemon.child_procs/1` minus idle code kernels."
  def blocking_procs(run, procs_fn \\ &Polianka.Jcode.Daemon.child_procs/1) do
    run |> procs_fn.() |> Enum.reject(fn {_pid, cmd} -> Regex.match?(@kernel, cmd) end)
  end

  @doc "The action a row plans: skip, restart, or the reason it waits."
  def action(:current, _p, _peers), do: "skip_current"
  def action(:unknown, _p, _peers), do: "skipped: no build record"

  def action(:stale, p, peers) do
    cond do
      p.busy -> "waiting: a turn, ask or background task runs" <> kid_hint(p[:busy_why])
      Enum.any?(peers, & &1.busy) -> "waiting: shared run busy"
      (p[:kids] || 0) > 0 -> "waiting: a child process runs" <> kid_hint(p[:kid_cmd])
      p[:swarm] == true -> "waiting: a swarm helper runs"
      true -> "would_restart"
    end
  end

  @doc "The snapshot the edge runtime keeps: the current build label and the plan rows."
  def snapshot(probes, current_bin, current_id),
    do: %{current: label(current_bin), rows: rows(probes, current_bin, current_id)}

  @doc "Publish a snapshot for health readers. Written only when it changed (persistent_term writes are global)."
  def put(snap) do
    if :persistent_term.get(@key, nil) != snap, do: :persistent_term.put(@key, snap)
    :ok
  end

  @doc "The `builds` row of health: the current build and how many live sessions run each state."
  def health do
    case :persistent_term.get(@key, nil) do
      nil ->
        %{
          current: nil,
          live: 0,
          stale: 0,
          unknown: 0,
          stale_sessions: [],
          blocked: [],
          probed: false
        }

      %{current: cur, rows: rows} ->
        counts = Enum.frequencies_by(rows, & &1["state"])

        %{
          current: cur,
          live: length(rows),
          stale: counts["stale"] || 0,
          unknown: counts["unknown"] || 0,
          stale_sessions:
            for(r <- rows, r["state"] == "stale", do: String.slice(r["session"], 0, 8)),
          # what holds each stale session: a turn, a child process, a swarm helper (the action of its row)
          blocked:
            for(
              r <- rows,
              r["state"] == "stale" and String.starts_with?(r["action"] || "", "waiting"),
              do: %{
                session: String.slice(r["session"], 0, 8),
                held_by: String.replace_prefix(r["action"], "waiting: ", "")
              }
            ),
          probed: true
        }
    end
  end

  @doc "Health warnings: sessions still on an old jcode build (none without a snapshot)."
  def warnings do
    h = health()

    if h.stale > 0 do
      [
        %{
          topic: nil,
          warning:
            "#{h.stale} live session(s) run an old jcode build; the current build is #{h.current}. The relaunch_stale action moves them once they are idle." <>
              blocked_hint(h.blocked)
        }
      ]
    else
      []
    end
  end

  defp blocked_hint([]), do: ""

  defp blocked_hint(blocked) do
    shown = blocked |> Enum.take(3) |> Enum.map_join("; ", &"#{&1.session}: #{&1.held_by}")
    more = if length(blocked) > 3, do: " (+#{length(blocked) - 3} more)", else: ""
    " Held now: #{shown}#{more}."
  end

  @doc "Resolve symlinks in every component of a path (readlink only). nil after too many links."
  def realpath(path) when is_binary(path), do: walk(tl(Path.split(Path.expand(path))), "/", 0)

  defp walk(_parts, _acc, hops) when hops > @max_hops, do: nil
  defp walk([], acc, _hops), do: acc

  defp walk([part | rest], acc, hops) do
    cur = Path.join(acc, part)

    case :file.read_link_all(cur) do
      {:ok, target} ->
        next = Path.expand(IO.chardata_to_string(target), acc)
        walk(tl(Path.split(next)) ++ rest, "/", hops + 1)

      {:error, _} ->
        walk(rest, cur, hops)
    end
  end

  defp launched_label(:current, _p, cur, _bin), do: cur
  defp launched_label(:stale, p, _cur, bin), do: old_label(p.launched, bin)
  defp launched_label(:unknown, _p, _cur, _bin), do: "unknown"

  defp versions_dir(bin) when is_binary(bin) do
    with p when is_binary(p) <- realpath(bin),
         true <- Path.basename(p) == "jcode",
         versions = Path.dirname(Path.dirname(p)),
         true <- Path.basename(versions) == "versions" do
      versions
    else
      _ -> nil
    end
  end

  defp versions_dir(_), do: nil
end
