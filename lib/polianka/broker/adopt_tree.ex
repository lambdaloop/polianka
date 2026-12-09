defmodule Polianka.Broker.AdoptTree do
  @moduledoc """
  The owner line for a worktree an approved run just added with `git worktree add`.

  `Polianka.Broker.AutoRun` fast-forwards an own branch into main with no card only when the worktree's owner
  line names the requesting session. `hub_worktree create` writes that line. A session that works on another repo
  (where `hub_worktree` refuses the repo) adds its worktree through an approved `git worktree add` run instead, so no
  line was ever written and every merge of that branch fell back to a card. When such a run exits 0, the tree it
  added belongs to the session that asked for it, the same as a tree made by `hub_worktree create`.
  """
  require Logger
  alias Polianka.Worktrees.Git

  @doc """
  Write the owner line for the tree a successful `git worktree add` request created. Any other request, or a
  request whose tree is not on disk yet, writes nothing. A failure is logged and never raised: the run that
  called this has already finished its work.
  """
  def adopt(%{"argv" => argv, "cwd" => cwd, "session" => session} = rec) when is_binary(session) and is_binary(cwd) do
    with {:ok, tree} <- added_tree(argv, cwd),
         true <- File.exists?(Path.join(tree, ".git")) do
      topic = if is_binary(rec["topic"]), do: rec["topic"], else: ""

      extra = %{
        "purpose" => "made by an approved git worktree add",
        "created" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      Git.write_owner(tree, session, topic, extra)
    end

    :ok
  rescue
    e ->
      Logger.warning("broker: could not record the owner of an added worktree: #{Exception.message(e)}")
      :ok
  end

  def adopt(_rec), do: :ok

  @doc "The absolute path a `git worktree add` argv creates (repo from `git -C <dir>` or cwd), or :error."
  def added_tree(["git", "-C", dir | rest], cwd) when is_binary(dir), do: add_path(rest, Path.expand(dir, cwd))
  def added_tree(["git" | rest], cwd), do: add_path(rest, Path.expand(cwd))
  def added_tree(_argv, _cwd), do: :error

  defp add_path(["worktree", "add" | args], base) do
    case first_positional(args) do
      nil -> :error
      path -> {:ok, Path.expand(path, base)}
    end
  end

  defp add_path(_rest, _base), do: :error

  # git worktree add [-b|-B <branch>] [flags] <path> [<commit-ish>]: the first argument that is not a flag
  # or a flag's value
  defp first_positional(["-b", _ | rest]), do: first_positional(rest)
  defp first_positional(["-B", _ | rest]), do: first_positional(rest)
  defp first_positional(["-" <> _ | rest]), do: first_positional(rest)
  defp first_positional([path | _]), do: path
  defp first_positional([]), do: nil
end
