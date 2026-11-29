defmodule Polianka.Edge.Runtime.RootsExtra do
  @moduledoc """
  Extra text for Lili's answer to a root guard card (G32, TS deliverAnswer): the audit card's "worktree"
  option moves the saved patch onto a new worktree branch, a pre-approval card mints a one-use grant.
  Split out of Roots, which delegates the public entry points (Root.Server calls them by MFA).
  """
  require Logger

  @doc false
  # G32 (TS deliverAnswer): extra text for Lili's answer to a guard card. :audit "worktree" moves
  # the saved patch onto a new worktree branch (the checkout revert is the topic server's audit task);
  # :pre_approval mints a one-use grant for exactly that action (05 §6.7). nil = nothing to add.
  def root_extra(topic, repo, kind, ask, ans)

  def root_extra(_topic, repo, :audit, ask, %{"option" => "worktree"}) when is_binary(repo) do
    a = Polianka.Root.Audit.audit(ask) || %{}
    mover = Polianka.Config.get(:test_audit_mover) || (&audit_move/3)

    case mover.(repo, a["patch"], List.first(List.wrap(a["suspects"]))) do
      {:ok, name} ->
        name

      e ->
        Logger.warning("edge runtime: audit move to worktree: #{inspect(e, limit: 5)}")
        nil
    end
  end

  def root_extra(topic, _repo, :pre_approval, ask, ans) do
    opt = ans["option"]
    act = ask["action"]

    if is_map(act) and opt in [nil, "approve", "yes", "edit"] do
      attrs = pre_approval_attrs(topic, ask, ans, act)
      grant = Polianka.Config.get(:test_pre_approval_grant)

      case grant.(attrs) do
        {:error, _} = e ->
          Logger.warning("edge runtime: pre-approval grant: #{inspect(e)}")
          nil

        _ ->
          "Pre-approved: run exactly that command now."
      end
    end
  end

  def root_extra(_topic, _repo, _kind, _ask, _ans), do: nil

  defp pre_approval_attrs(topic, ask, ans, act) do
    cls = to_string(ask["irreversible_class"])
    input = act["input"] || %{}
    pat = input["command"] || input["cmd"] || JSON.encode!(input)
    now = System.system_time(:millisecond)

    %{
      "cls" => cls,
      "class" => cls,
      "pattern" => pat,
      "scope" => %{"class" => cls, "pattern" => pat},
      "when" => "session",
      "session" => ask["session"],
      "topic" => topic,
      "ask" => ask["id"],
      "by" => ans["by"] || ans["actor"] || "human",
      "max_uses" => 1,
      "uses_left" => 1,
      "via" => "card",
      "note" => "pre-approval: #{cls} #{String.slice(to_string(pat), 0, 120)}",
      "expires_at" => (now + 2 * 3_600_000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    }
  end

  @doc false
  # a new worktree branch from HEAD with the saved audit patch applied and committed
  def audit_move(repo, patch_rel, _owner) do
    name = "audit-" <> Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
    dest = Path.join([repo, "dev", "worktrees", name])

    case spawned(Polianka.Worktrees.spawn(repo, dest, name, base: "HEAD"), repo) do
      {:ok, info} -> apply_moved(repo, info, patch_rel, name)
      other -> move_failed(other)
    end
  end

  defp apply_moved(repo, info, patch_rel, name) do
    with {:ok, patch} <- patch_file(patch_rel, repo),
         {:ok, _} <- Polianka.Worktrees.Git.run(info.path, ["apply", "--whitespace=nowarn", patch], timeout: 20_000),
         :ok <- commit_moved(repo, info.path) do
      {:ok, name}
    else
      failure ->
        drop_tree(repo, info.path)
        move_failed(failure)
    end
  end

  # a failed move must not leave a half-made audit tree behind
  defp drop_tree(repo, path) do
    with {:ok, h} <- Polianka.Worktrees.recycle(repo, path), do: Polianka.Worktrees.await(repo, h)
  end

  defp move_failed({:error, e} = err) do
    Logger.warning("edge runtime: audit move failed: #{inspect(e, limit: 5)}")
    err
  end

  defp move_failed(e) do
    Logger.warning("edge runtime: audit move failed: #{inspect(e, limit: 5)}")
    {:error, e}
  end

  defp patch_file(rel, repo) when is_binary(rel) do
    path = Path.expand(rel, repo)
    if File.regular?(path), do: {:ok, path}, else: {:error, :patch_missing}
  end

  defp patch_file(_, _), do: {:error, :patch_missing}

  defp commit_moved(repo, path) do
    with {:ok, h} <- Polianka.Worktrees.commit(repo, path, "Move uncommitted changes out of the checkout"),
         {:error, _} = err <- Polianka.Worktrees.await(repo, h) do
      err
    else
      {:error, _} = err -> err
      _ -> :ok
    end
  end

  @doc false
  def spawned({:pending, h}, repo), do: Polianka.Worktrees.await(repo, h)
  def spawned(r, _), do: r
end
