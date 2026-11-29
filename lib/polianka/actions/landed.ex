defmodule Polianka.Actions.Landed do
  @moduledoc false
  # `deploy` only ships what is landed on the repo's main line (TS refuseUnlanded).

  @doc """
  #6 (TS refuseUnlanded): `deploy` ships only what is on the repo's main line. For each known
  repo where `ref` resolves, the commit must be an ancestor of the main line: `origin/HEAD`,
  else a local `main`, else `master` (never the checked-out branch). `:ok` or `{:refused, msg}`.
  """
  def landed_check(git, repos, ref) do
    case check_repos(git, repos, ref) do
      :unresolved ->
        {:refused,
         "deploy refused: #{ref} does not resolve to a commit in any known repo, so it cannot be shown to be landed. Nothing ran; check the ref (a landed sha or main) and request it again."}

      res ->
        res
    end
  end

  defp check_repos(git, repos, ref) do
    Enum.reduce_while(repos, :unresolved, fn repo, ok ->
      case git.(repo, ["rev-parse", "--verify", "-q", ref <> "^{commit}"]) do
        {sha, 0} when is_binary(sha) and sha != "" ->
          sha = String.trim(sha)
          main = main_line(git, repo)

          case main && git.(repo, ["merge-base", "--is-ancestor", sha, main]) do
            {_, 0} ->
              {:halt, :ok}

            {_, :error} ->
              # git could not answer in time: not "not landed"
              {:halt,
               {:refused,
                "deploy refused: could not check in time that #{ref} is landed on main (git was slow). Nothing ran; request it again."}}

            _ ->
              {:halt,
               {:refused,
                "deploy refused: #{ref} (#{String.slice(sha, 0, 10)}) is not on #{main || "main"}, so it is not landed. Next: land it first — hub_worktree{op:\"land\", name:\"<your worktree>\", tests:\"<what you ran>\"} — then request the deploy again with the landed sha (or main). Only landed commits ship."}}
          end

        {_, :error} ->
          # git could not answer (timeout or exception): refuse rather than ship a ref nobody could check
          {:halt,
           {:refused,
            "deploy refused: could not check in time that #{ref} is landed on main (git was slow). Nothing ran; request it again."}}

        _ ->
          {:cont, ok}
      end
    end)
  end

  # the main branch: git config polianka.main, else origin/HEAD, else a local main, else master
  defp main_line(git, repo) do
    case git.(repo, ["config", "--get", "polianka.main"]) do
      {m, 0} when m != "" ->
        String.trim(m)

      _ ->
        case git.(repo, ["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"]) do
          {m, 0} when m != "" ->
            String.trim(m) |> String.replace_prefix("origin/", "")

          _ ->
            Enum.find(
              ["main", "master"],
              &match?({_, 0}, git.(repo, ["rev-parse", "--verify", "-q", "refs/heads/" <> &1]))
            )
        end
    end
  end
end
