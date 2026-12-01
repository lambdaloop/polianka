defmodule Polianka.Tools.Worktree.Scan do
  @moduledoc """
  The owned trees of each known repo, for load and for hub_worktree list, with the time each phase took.

  `scan_timed/3` returns `{[{repo, rows, trees, legacy}], timings}`. Mode `:sync` reads a repo with no stored snapshot in
  the caller. Mode `:list` reads within the list budget (see `ListSnapshots`), so a list never waits on git for long.
  """

  alias Polianka.Tools.Worktree.{ListSnapshots, Trees}
  alias Polianka.Worktrees.Snapshot

  @doc false
  def scan_timed(ctx, only \\ nil, mode \\ :sync) do
    prefix = "polianka/wt/#{ctx.topic}/"
    started = System.monotonic_time(:millisecond)

    {known_us, repos} =
      :timer.tc(fn -> if only in [nil, ""], do: Trees.known_repos(ctx), else: [Trees.resolve_repo(ctx, only)] end)

    scanned =
      for {repo, source, snap, snap_ms} <- snapshots(repos, mode, started) do
        {rows_us, rows} = :timer.tc(fn -> owned_rows(repo, snap, prefix) end)

        {{repo, rows, snap.trees, Map.get(snap, :legacy, %{})},
         %{"repo" => Path.basename(repo), "source" => source, "snapshot_ms" => snap_ms, "rows_ms" => ms_of(rows_us)}}
      end

    {Enum.map(scanned, &elem(&1, 0)),
     %{"known_repos_ms" => ms_of(known_us), "repos" => Enum.map(scanned, &elem(&1, 1))}}
  end

  # per repo: {repo, source, snapshot, ms}. "stored": in memory (a stale one refreshes in the background). "read": none
  # was stored, so it is read here, in the caller.
  defp snapshots(repos, :sync, _started) do
    for repo <- repos do
      stored = Snapshot.get(repo) != nil
      {us, snap} = :timer.tc(fn -> Trees.snapshot(repo) end)

      source =
        cond do
          Map.get(snap, :unavailable) -> "unavailable"
          stored -> "stored"
          true -> "read"
        end

      {repo, source, snap, ms_of(us)}
    end
  end

  defp snapshots(repos, :list, started), do: ListSnapshots.snapshots(repos, started)

  defp owned_rows(repo, snap, prefix) do
    real_of = Map.get(snap, :real, %{})

    for t <- snap.trees, String.starts_with?(t.branch || "", prefix) do
      name = String.replace_prefix(t.branch, prefix, "")
      info = Map.get(snap.owners, Map.get_lazy(real_of, t.path, fn -> Trees.real(t.path) end)) || %{}

      %{
        "name" => name,
        "path" => t.path,
        "branch" => t.branch,
        "repo" => repo,
        "owner" => info["session"],
        "purpose" => info["purpose"],
        "created_at" => info["created"],
        "base_commit" => nil,
        "landed" => MapSet.member?(snap.merged, {t.branch, t.head}),
        "prunable" => t.prunable
      }
    end
  end

  defp ms_of(us), do: div(us, 1000)
end
