defmodule Polianka.Topic.Move do
  @moduledoc """
  Move a topic's folder on disk and undo it. The folder is renamed (`File.rename/2`: same filesystem only, checked in
  the plan), a symlink is left at the old path so everything that stored it (session cwds and worktree records, sandbox
  binds, jcode homes, launchers) keeps resolving, git worktrees inside are repaired
  (`git worktree repair`, best effort), and `topic.root_moved` (`from`, `to`, `undo_of`) is appended: the projection
  then shows the new folder. A failed step rolls the earlier ones back. Undo removes the symlink, moves the folder
  back and appends a `topic.root_moved` whose `undo_of` is the seq it reverses.

  `use/4` is the other kind: the topic takes an existing folder (maybe another topic's) and nothing on disk moves;
  its undo points the topic back.

  Runs on the node that holds the folder, after `Polianka.Topic.Ops.move_plan/3` said no live sessions.
  """
  alias Polianka.EventStore.Reader
  alias Polianka.Persist.Raw
  alias Polianka.Topic

  @t 30_000

  @doc "Move `tid`'s folder `from` to `to`. `{:ok, %{from, to, repaired}}` or `{:error, reason}`."
  def run(tid, from, to, ctx \\ %{}), do: move(tid, from, to, ctx, nil, true)

  @doc """
  Let `tid` use the existing folder `to` instead of `from`: nothing on disk moves (topics may share a folder), only
  `topic.root_moved` with `"mode" => "use"` is appended. `{:ok, %{from, to, mode}}` or `{:error, reason}`.
  """
  def use(tid, from, to, ctx \\ %{}) do
    with :ok <- announce(tid, from, to, ctx, nil, :use),
         do: {:ok, %{"from" => from, "to" => to, "mode" => "use"}}
  end

  @doc "Undo the newest move that is not an undo and not undone. `{:error, :nothing_to_undo | :link_changed}`."
  def undo(tid, ctx \\ %{}) do
    with {:ok, evs} <- Reader.of_type(Polianka.Topic.Store.name(tid), tid, "topic.root_moved", 50),
         %{"seq" => seq, "payload" => %{"from" => from, "to" => to} = p} <- target(evs) do
      if p["mode"] == "use", do: undo_use(tid, from, to, ctx, seq), else: undo_move(tid, from, to, ctx, seq)
    else
      nil -> {:error, :nothing_to_undo}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  defp undo_use(tid, from, to, ctx, seq) do
    with :ok <- announce(tid, to, from, ctx, seq, :use),
         do: {:ok, %{"from" => to, "to" => from, "mode" => "use"}}
  end

  defp undo_move(tid, from, to, ctx, seq) do
    with :ok <- link_intact(from, to),
         :ok <- File.rm(from) do
      case move(tid, to, from, ctx, seq, false) do
        {:ok, _} = ok ->
          ok

        err ->
          _ = Raw.symlink(:workfile, to, from)
          err
      end
    end
  end

  @doc "The move to revert, from `events` oldest first: the newest root move that is not an undo and not undone."
  def target(events) do
    undone = events |> Enum.map(& &1["payload"]["undo_of"]) |> Enum.reject(&is_nil/1) |> MapSet.new()

    events
    |> Enum.filter(&(&1["payload"]["undo_of"] == nil and not MapSet.member?(undone, &1["seq"])))
    |> List.last()
  end

  defp link_intact(from, to) do
    case File.read_link(from) do
      {:ok, ^to} -> if File.dir?(to), do: :ok, else: {:error, :folder_missing}
      _ -> {:error, :link_changed}
    end
  end

  defp move(tid, from, to, ctx, undo_of, link?) do
    with :ok <- rename(from, to),
         :ok <- link(from, to, link?),
         repaired = repair(to),
         :ok <- announce(tid, from, to, ctx, undo_of, link?) do
      {:ok, %{"from" => from, "to" => to, "repaired" => repaired}}
    end
  end

  # the destination's parent may be a folder made in the Move browser ("Create folder here"): create it first
  defp rename(from, to) do
    case with(:ok <- File.mkdir_p(Path.dirname(to)), do: Raw.rename(:workfile, from, to)) do
      :ok -> :ok
      {:error, why} -> {:error, {:rename_failed, why}}
    end
  end

  defp link(_from, _to, false), do: :ok

  defp link(from, to, true) do
    case Raw.symlink(:workfile, to, from) do
      :ok ->
        :ok

      {:error, why} ->
        _ = Raw.rename(:workfile, to, from)
        {:error, {:symlink_failed, why}}
    end
  end

  # how: :use (nothing moved on disk), or whether the move left a link at the old path
  defp announce(tid, from, to, ctx, undo_of, how) do
    mode = if how == :use, do: "use", else: "move"

    payload = %{
      "mode" => mode,
      "topic" => tid,
      "from" => from,
      "to" => to,
      "undo_of" => undo_of,
      "actor" => ctx[:actor],
      "via" => ctx[:via]
    }

    take = if mode == "use", do: "now uses the folder #{to}", else: "folder moved to #{to}"
    ev = %{"type" => "topic.root_moved", "takeaway" => take, "payload" => payload}

    case Topic.append(tid, [ev], @t) do
      {:ok, _} ->
        :ok

      other when mode == "use" ->
        {:error, {:append_failed, other}}

      other ->
        if how == true, do: File.rm(from)
        _ = Raw.rename(:workfile, to, from)
        {:error, {:append_failed, other}}
    end
  end

  # repos in the folder (itself, or one level down) with checkouts under dev/worktrees
  defp repair(dir) do
    for repo <- [dir | children(dir)],
        File.exists?(Path.join(repo, ".git")),
        wts = worktrees(repo),
        wts != [] do
      {_, code} =
        System.cmd("git", ["-C", repo, "worktree", "repair" | wts],
          stderr_to_stdout: true,
          env: [{"GIT_TERMINAL_PROMPT", "0"}]
        )

      %{"repo" => repo, "worktrees" => length(wts), "ok" => code == 0}
    end
  end

  defp children(dir), do: for(n <- list(dir), p = Path.join(dir, n), File.dir?(p), do: p)

  defp worktrees(repo) do
    base = Path.join(repo, "dev/worktrees")
    for n <- list(base), p = Path.join(base, n), File.exists?(Path.join(p, ".git")), do: p
  end

  defp list(dir) do
    case File.ls(dir) do
      {:ok, l} -> l
      _ -> []
    end
  end
end
