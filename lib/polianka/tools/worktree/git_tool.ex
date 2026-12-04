defmodule Polianka.Tools.Worktree.GitTool do
  @moduledoc """
  The hub_git read and apply ops: allowlisted read-only git and patch application.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git

  # Long options that run commands, write files, read outside the repo or contact remotes, on any
  # subcommand. git accepts any unique prefix of a long option (`--open-files-in=cmd`), so an argument
  # is refused when its name is a prefix of one of these.
  @git_bad_long ~w(output ext-diff textconv filters upload-pack receive-pack exec open-files-in-pager
                   no-index paginate config-env git-dir work-tree namespace super-prefix exec-path
                   remote contents ignore-revs-file)
  # Short option clusters containing -O (grep: open files in pager), e.g. `-nO`.
  @git_bad_short ~r/^-[A-Za-z0-9]*O/
  @git_ro ~w(log diff show status rev-parse ls-files ls-tree blame grep describe shortlog cat-file
             rev-list merge-base name-rev show-ref for-each-ref whatchanged count-objects check-ignore version)
  # Config forced on every read: no fsmonitor/pager/hook/external-diff commands from repo config.
  @git_safe_cfg [
    "--no-pager",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.pager=cat",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "core.sshCommand=false",
    "-c",
    "protocol.allow=never"
  ]
  @git_safe_env [
    {"GIT_OPTIONAL_LOCKS", "0"},
    {"GIT_PAGER", "cat"},
    {"PAGER", "cat"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_EXTERNAL_DIFF", nil},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_ASKPASS", "false"},
    {"SSH_ASKPASS", "false"},
    {"GIT_SSH_COMMAND", "false"},
    {"GIT_EDITOR", "false"},
    {"GIT_DIR", nil},
    {"GIT_WORK_TREE", nil},
    {"GIT_CONFIG_PARAMETERS", nil},
    {"GIT_CONFIG_COUNT", nil}
  ]
  @max_out 24_000

  # ------------------------------------------------------------------ hub_git read / apply

  @doc false
  def git_read(ctx, args) do
    read_checks(args)
    base = Trees.main_checkout(ctx[:cwd] || Trees.root(ctx)) || Trees.root(ctx)

    {dir, args} =
      case args do
        ["-C", d | rest] -> {git_dir_allowed!(ctx, base, d), rest}
        _ -> {base, args}
      end

    # git would walk up from a folder that is no repo and find whatever sits above it (a dotfiles repo on the
    # home folder): only a folder inside a project repo is read
    unless Trees.main_checkout(dir),
      do: Util.fail("not_a_git_repo", "#{dir} is not inside a git repo of its own; pass -C <dir inside the repo>")

    args =
      case args do
        [sub | rest] when sub in ~w(diff show log whatchanged) -> [sub, "--no-ext-diff", "--no-textconv" | rest]
        _ -> args
      end

    capped(run_read(dir, @git_safe_cfg ++ args))
  end

  defp read_checks(args) do
    if args == [],
      do: Util.fail("bad_args", "op read needs args, e.g. {op:\"read\", args:[\"log\",\"--oneline\",\"-5\"]}")

    if Enum.any?(args, &String.contains?(&1, ["\n", <<0>>])), do: Util.fail("bad_args", "no newlines in git arguments")

    if why = git_not_ro(args),
      do:
        Util.fail(
          "not_read_only",
          "git #{hd(args)} is not read-only here (#{why}). To change things: hub_git apply/commit on a worktree, then land."
        )
  end

  defp run_read(dir, args) do
    {out, _} =
      try do
        case Git.code(dir, args, timeout: 30_000, env: @git_safe_env, lock: false) do
          {:ok, c, o} -> {o, c}
          {:error, e} -> {"git: #{inspect(e)}", 1}
        end
      rescue
        e -> {Exception.message(e), 1}
      end

    String.trim(out)
  end

  defp capped(out) do
    cond do
      out == "" ->
        "(no output)"

      String.length(out) > @max_out ->
        String.slice(out, 0, @max_out) <> "\n… (#{String.length(out)} chars; narrow the query)"

      true ->
        out
    end
  end

  # `-C dir` must resolve (symlinks included) to the topic checkout or one of its worktrees.
  defp git_dir_allowed!(ctx, base, d) do
    r = Polianka.GitLock.realpath(Path.expand(d, base))

    roots =
      [base | Enum.map(Trees.load(ctx), & &1["path"])]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Polianka.GitLock.realpath/1)

    if Enum.any?(roots, &(r == &1 or String.starts_with?(r, &1 <> "/"))) and File.dir?(r),
      do: r,
      else: Util.fail("not_read_only", "git -C #{d} is outside this topic's checkout and worktrees")
  end

  @doc "Why `git args` is not read-only, or nil. Only a leading `-C <dir>` global option is allowed."
  def git_not_ro(args) do
    rest0 =
      case args do
        ["-C", _ | r] -> r
        r -> r
      end

    {sub, rest} =
      case rest0 do
        [] -> {"status", []}
        [s | r] -> {s, r}
      end

    cond do
      String.starts_with?(sub, "-") ->
        "global git option #{sub} is not allowed (only a leading -C <worktree>)"

      bad = Enum.find(rest, &bad_opt?/1) ->
        "option #{bad} can run commands, write files or leave the repo"

      sub in @git_ro or ro_extra?(sub, rest) ->
        nil

      true ->
        "git #{sub} changes the repository or is not allowlisted"
    end
  end

  defp bad_opt?("--"), do: false

  defp bad_opt?("--" <> long) do
    name = long |> String.split("=", parts: 2) |> hd()
    name != "" and Enum.any?(@git_bad_long, &String.starts_with?(&1, name))
  end

  defp bad_opt?("-" <> _ = short), do: Regex.match?(@git_bad_short, short)
  defp bad_opt?(_), do: false

  # subcommands that are read-only only with certain arguments
  defp ro_extra?("branch", rest), do: ro_branch?(rest)
  defp ro_extra?("tag", rest), do: ro_tag?(rest)
  defp ro_extra?("remote", rest), do: ro_remote?(rest)
  defp ro_extra?("stash", rest), do: List.first(rest) in ["list", "show"]
  defp ro_extra?("worktree", rest), do: List.first(rest) == "list"
  # `reflog expire` and `reflog delete` rewrite the reflogs; plain `reflog`, `show` and `exists` do not
  defp ro_extra?("reflog", rest), do: List.first(rest) not in ["expire", "delete"]
  defp ro_extra?("config", rest), do: ro_config?(rest)
  defp ro_extra?(_sub, _rest), do: false

  defp ro_branch?(rest) do
    br =
      ~r/^(-a|-r|-v|-vv|--all|--remotes|--list|-l|--show-current|--contains|--merged|--no-merged|--points-at|--sort=.*|--format=.*)$/

    Enum.all?(rest, fn x ->
      Regex.match?(br, x) or
        (not String.starts_with?(x, "-") and
           ("--list" in rest or
              Enum.any?(rest, &Regex.match?(~r/^--(contains|merged|no-merged|points-at)$/, &1))))
    end)
  end

  defp ro_tag?(rest) do
    Enum.all?(rest, fn x ->
      Regex.match?(~r/^(-l|--list|-n\d*|--contains|--sort=.*)$/, x) or "-l" in rest or "--list" in rest
    end)
  end

  defp ro_remote?(rest) do
    Enum.all?(rest, fn x ->
      x in ["-v", "get-url"] or (not String.starts_with?(x, "-") and List.first(rest) == "get-url")
    end)
  end

  defp ro_config?(rest) do
    Enum.any?(rest, &(&1 in ["--get", "--get-all", "--list", "-l", "--get-regexp"])) and
      not Enum.any?(
        rest,
        &(&1 in [
            "--file",
            "-f",
            "--blob",
            "--global",
            "--system",
            "--add",
            "--unset",
            "--unset-all",
            "--replace-all",
            "--edit",
            "-e",
            "--rename-section",
            "--remove-section"
          ] or String.starts_with?(&1, "--file="))
      )
  end

  @doc false
  def git_apply(ctx, name, patch) do
    w = Trees.git_must(ctx, name)
    if String.trim(patch) == "", do: Util.fail("bad_args", "patch: the unified diff text")
    if byte_size(patch) > 2_000_000, do: Util.fail("bad_args", "patch is over 2 MB; split it")
    check_patch_paths(patch)
    apply_patch_file(w, patch)

    st =
      case Git.run(w["path"], ["diff", "--shortstat"]) do
        {:ok, o} -> String.trim(o)
        _ -> ""
      end

    "Applied to #{w["name"]} (not committed): #{if st == "", do: "no change", else: st}. Next: hub_git{op:\"commit\", worktree:\"#{w["name"]}\", message:\"<one line>\"}, then {op:\"land\", worktree:\"#{w["name"]}\", tests:\"…\"}."
  end

  defp check_patch_paths(patch) do
    for [_, f] <- Regex.scan(~r/^(?:---|\+\+\+) (?:a\/|b\/)?(\S+)/m, patch), f != "/dev/null" do
      if String.starts_with?(f, "/") or ".." in String.split(f, "/") or Regex.match?(~r/^\.git(\/|$)/, f),
        do: Util.fail("bad_args", "patch path #{f} is outside the worktree (no absolute paths, .., .git)")
    end
  end

  defp apply_patch_file(w, patch) do
    pf = Path.join(System.tmp_dir!(), "pk-patch-#{System.unique_integer([:positive])}")
    Raw.write!(:export, pf, patch)

    try do
      case Git.run(w["path"], ["apply", "--check", "--whitespace=nowarn", pf]) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Util.fail(
            "apply_failed",
            "the patch does not apply to #{w["name"]}: #{Util.detail(e)}. Regenerate it against the worktree's files (hub_git read {args:[\"-C\",\"#{w["path"]}\",\"diff\"]})."
          )
      end

      case Git.run(w["path"], ["apply", "--whitespace=nowarn", pf]) do
        {:ok, _} -> :ok
        {:error, e} -> Util.fail("apply_failed", Util.detail(e))
      end
    after
      File.rm(pf)
    end
  end
end
