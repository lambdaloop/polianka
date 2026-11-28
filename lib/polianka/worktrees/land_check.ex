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
  Runs the land check. The manager's runs on the hub host as before. A session's check runs the tree's own code
  (mix.exs, the tests), so it runs inside that session's sandbox with `dir` writable: the binds and masks of its
  daemon, no more. The check is refused when the hub sandboxes sessions and the session's sandbox cannot be built.
  """
  def run(ctx, cmd, dir, timeout) do
    if Worktree.manager?(ctx), do: Util.run_check(cmd, dir, timeout), else: run_in_sandbox(ctx, cmd, dir, timeout)
  end

  defp run_in_sandbox(ctx, cmd, dir, timeout) do
    scope_of = Application.get_env(:polianka, :land_check_scope_of, &Polianka.Edge.Runtime.HostDeps.scope_of/1)

    case safe_scope(scope_of, ctx.session_id) do
      {:ok, %{sandbox: inp}} when is_map(inp) ->
        inp = inp |> Map.new() |> Map.update(:extra_rw, [dir], &[dir | List.wrap(&1)])

        case Polianka.Watches.Runner.sandbox_argv(inp, cmd, dir) do
          {:ok, argv} -> Util.run_argv(argv, dir, timeout)
          {:error, why} -> refuse("your sandbox could not be built (#{why})")
        end

      {:ok, %{sandbox: nil}} ->
        Util.run_check(cmd, dir, timeout)

      other ->
        if sandboxed_hub?(),
          do: refuse("your sandbox is unknown (#{inspect(other)})"),
          else: Util.run_check(cmd, dir, timeout)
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

  defp sandboxed_hub? do
    Polianka.Sandbox.Session.enabled?()
  rescue
    _ -> false
  end

  defp refuse(why),
    do:
      Util.fail(
        "check_sandbox",
        "the land check was not run: #{why}. It runs your tree's code, so it needs your sandbox."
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
