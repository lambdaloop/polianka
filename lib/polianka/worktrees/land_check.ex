defmodule Polianka.Worktrees.LandCheck do
  @moduledoc """
  The check a land runs. The manager's `check` argument wins and gets two minutes. With none, the repo's own check
  runs: git config `polianka.landcheck`, else the repo's `scripts/land_check.sh` (polianka-elixir: `mix lint`,
  then the partitioned suite). Whole-suite checks take minutes, so the repo's check gets an hour.

  A session's tree is its own to write, and the check runs unsandboxed on the hub host, so only the manager may
  name a check, and a session's land runs the main checkout's copy of the script, never the tree's.
  """
  alias Polianka.Tools.Worktree
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git
  alias Polianka.Worktrees.ScopeMemory

  @doc """
  Refuses a caller-named check from anyone but the manager: the command would run outside the sandbox.
  """
  def caller_check!(ctx, check) do
    if check not in [nil, ""] and not Worktree.manager?(ctx),
      do:
        Polianka.Tools.Worktree.Util.fail(
          "manager_only",
          "a check command runs on the hub host outside your sandbox, so only the manager may name one. Leave `check` out: the repo's own check runs on your land, and `tests` says what you ran."
        )

    :ok
  end

  @doc """
  Refuses a session's land unless its access bound has commit: the record its sandbox runs under (`access`
  of the sandbox input). The manager lands any tree. The refusal names the bound and sends the land to the
  manager, not to a card.
  """
  def commit_gate!(ctx, name) do
    if Worktree.manager?(ctx), do: :ok, else: commit_bound!(ctx, name)
  end

  defp commit_bound!(ctx, name) do
    case read_scope(ctx.session_id) do
      {:ok, %{sandbox: %{} = inp}} ->
        if commit_on?(inp), do: :ok, else: refuse_commit(name, "commit is off in this session's access bound")

      {:ok, %{sandbox: nil}} ->
        if sandboxed_hub?(),
          do: refuse_commit(name, "this session has no sandbox, so no bound to land under"),
          else: :ok

      {:unknown, reason} ->
        refuse_commit(name, "its access bound could not be read: #{reason}")
    end
  end

  defp commit_on?(inp) do
    acc = Map.get(inp, :access) || Map.get(inp, "access") || %{}
    Map.get(acc, "commit") == true or Map.get(acc, :commit) == true
  end

  defp refuse_commit(name, cause),
    do:
      Util.fail(
        "refused",
        "#{name} was not landed: #{cause}. Ask the manager to land it, or to give this topic commit access."
      )

  @doc """
  Runs the land check. The manager's runs on the hub host as before. A session's check runs the tree's own code
  (mix.exs, the tests), so it runs inside that session's sandbox with `dir` writable: the binds and masks of its
  daemon, no more. The check is refused when the hub sandboxes sessions and the session's sandbox cannot be built.
  """
  # `on_line` (nil or a 1-arity fun) gets each line of the check's output as it arrives (stage markers, see LandJobs)
  def run(ctx, cmd, dir, timeout, log \\ nil, on_line \\ nil) do
    if Worktree.manager?(ctx),
      do: Util.run_check(cmd, dir, timeout, log, on_line),
      else: run_in_sandbox(ctx, cmd, dir, timeout, log, on_line)
  end

  defp run_in_sandbox(ctx, cmd, dir, timeout, log, on_line) do
    case read_scope(ctx.session_id) do
      {:ok, %{sandbox: inp}} when is_map(inp) ->
        inp = inp |> Map.new() |> Map.update(:extra_rw, [dir], &[dir | List.wrap(&1)])

        case Polianka.Watches.Runner.sandbox_argv(inp, cmd, dir) do
          {:ok, argv} -> Util.run_argv(argv, dir, timeout, log, on_line)
          {:error, detail} -> refuse("your sandbox could not be built (#{detail})")
        end

      {:ok, %{sandbox: nil}} ->
        Util.run_check(cmd, dir, timeout, log, on_line)

      {:unknown, reason} ->
        if sandboxed_hub?(),
          do: refuse("your sandbox is unknown: #{reason}"),
          else: Util.run_check(cmd, dir, timeout, log, on_line)
    end
  end

  # The session's scope for a land: `{:ok, scope}` with a `sandbox` key (input map or nil), else `{:unknown, reason}`.
  # A read that times out (the runtime is busy under host load) reuses the last good scope for up to 10 min, as the
  # watches do. An error is never reused.
  defp read_scope(sid) do
    case safe_scope(Polianka.Config.get(:test_land_check_scope_of), sid) do
      {:ok, %{sandbox: sb} = sc} when is_map(sb) or is_nil(sb) ->
        ScopeMemory.put(sid, sc)
        {:ok, sc}

      {:timeout, reason} ->
        reuse_scope(sid, reason)

      {:error, reason} when is_binary(reason) ->
        {:unknown, "the read failed with an error (#{reason})"}

      other ->
        {:unknown, "the read failed with an error (#{inspect(other)})"}
    end
  end

  defp reuse_scope(sid, reason) do
    case ScopeMemory.recent(sid) do
      {:ok, sc} ->
        {:ok, sc}

      {:old, _age_ms} ->
        {:unknown, "the read timed out (#{reason}) and the last good scope is over 10 min old"}

      :none ->
        {:unknown, "the read timed out (#{reason}) and no scope was read before to reuse"}
    end
  end

  defp safe_scope(f, sid) do
    case f.(sid) do
      %{} = sc -> {:ok, sc}
      other -> other
    end
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp sandboxed_hub?, do: Polianka.Sandbox.Session.enabled?()

  defp refuse(reason),
    do:
      Util.fail(
        "check_sandbox",
        "the land check was not run: #{reason}. It runs your tree's code, so it needs your sandbox."
      )

  @doc "`{command | nil, timeout_ms}` for a land of `tree` into `repo` (`trusted?`: the caller is the manager)."
  def resolve(check, repo, tree, trusted?) do
    if check in [nil, ""],
      do: repo_check(repo, tree, trusted?),
      else: {to_string(check), Polianka.Config.get(:land_check_caller_ms)}
  end

  defp repo_check(repo, tree, trusted?) do
    cfg = Polianka.Config.repo(repo, :land_check) || git_config(repo)

    cond do
      cfg != "" ->
        {cfg, Polianka.Config.get(:land_check_repo_ms)}

      script = script(repo, tree, trusted?) ->
        {script, Polianka.Config.get(:land_check_repo_ms)}

      true ->
        {nil, Polianka.Config.get(:land_check_caller_ms)}
    end
  end

  # a session's land runs the main checkout's script (trusted: sessions cannot write it), not the tree's own copy
  defp script(_repo, tree, true) do
    if File.regular?(Path.join(tree, "scripts/land_check.sh")), do: "scripts/land_check.sh"
  end

  defp script(repo, _tree, false) do
    path = Path.join(repo, "scripts/land_check.sh")
    if File.regular?(path), do: "sh " <> shell_quote(path)
  end

  defp shell_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  defp git_config(repo),
    do:
      (case Git.code(repo, ["config", "--get", "polianka.landcheck"]) do
         {:ok, 0, o} -> String.trim(o)
         _ -> ""
       end)
end
