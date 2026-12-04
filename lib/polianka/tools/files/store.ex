defmodule Polianka.Tools.Files.Store do
  @moduledoc """
  Storage, git and event plumbing shared by the file tools: the topic's build and task files, locking, repo and path resolution, ask minting.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Files.SpecText
  alias Polianka.Tools.Files.BuildError
  alias Polianka.Worktrees.Git

  @doc false
  def fail(code, msg), do: raise(BuildError, code: code, message: msg)

  # ---------------------------------------------------------- storage

  @doc false
  def repo(ctx), do: ctx[:repo] || ctx[:cwd] || fail("no_repo", "no topic folder for this session")
  @doc false
  def dev_dir(ctx), do: ctx[:dev_dir] || Path.join(repo(ctx), "dev")
  @doc false
  def topic_dir(ctx), do: Path.join([dev_dir(ctx), "topics", to_string(ctx.topic)])
  @doc false
  def build_file(ctx), do: Path.join([topic_dir(ctx), "build", "build.json"])
  @doc false
  def tasks_file(ctx), do: Path.join([topic_dir(ctx), "build", "tasks.json"])

  @doc false
  def now(ctx), do: if(ctx[:now], do: ctx.now.(), else: DateTime.utc_now() |> DateTime.to_iso8601())

  @doc false
  def read_json(f, default) do
    case File.read(f) do
      {:ok, b} ->
        case JSON.decode(b) do
          {:ok, v} -> v
          _ -> default
        end

      _ ->
        default
    end
  end

  @doc false
  def write_json(f, v) do
    File.mkdir_p!(Path.dirname(f))
    Polianka.Persist.put_bytes!(:task_build, f, JSON.encode!(v))
  end

  def load(ctx) do
    case Polianka.Boundary.TaskFile.parse_build(read_json(build_file(ctx), nil)) do
      {:ok, gates} -> gates
      {:error, _refused} -> []
    end
  end

  defp save(ctx, gates), do: write_json(build_file(ctx), %{"schema" => "polianka.build/2", "gates" => gates})

  def get(ctx, p) do
    rel = rel(ctx, p)
    Enum.find(load(ctx), &(&1["spec_path"] == rel))
  end

  @doc false
  def put(ctx, g), do: locked(build_file(ctx), fn -> put_locked(ctx, g) end)

  defp put_locked(ctx, g) do
    all = load(ctx)

    all =
      case Enum.find_index(all, &(&1["spec_path"] == g["spec_path"])) do
        nil -> all ++ [g]
        i -> List.replace_at(all, i, g)
      end

    save(ctx, all)
    g
  end

  @doc false
  def rel(ctx, p) do
    r = repo(ctx)
    abs = Path.expand(p, r)

    case Path.relative_to(abs, r) do
      ^abs -> abs
      x -> x
    end
  end

  @doc false
  def abs(ctx, rel), do: Path.expand(rel, repo(ctx))

  # Paths an agent may hand to hub tools: its topic folder/worktree and dev/sessions/<name>,
  # checked after resolving symlinks. Returns the resolved path.
  defp allowed_roots(ctx) do
    name = session_dir_name(ctx, ctx.session_id)

    [ctx[:repo], ctx[:cwd], Path.join([dev_dir(ctx), "sessions", name])]
    |> Enum.concat(main_session_dirs(ctx, name))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Polianka.GitLock.realpath/1)
    |> Enum.uniq()
  end

  # a session working in a worktree (<main>/dev/worktrees/<tree>) still owns its folder in the main checkout
  defp main_session_dirs(ctx, name) do
    case ctx[:cwd] && Regex.run(~r{\A(.+)/dev/worktrees/[^/]+(?:/|\z)}, to_string(ctx[:cwd])) do
      [_, main] -> [Path.join([main, "dev", "sessions", name])]
      _ -> []
    end
  end

  @doc false
  def contained!(ctx, p, what) do
    r = Polianka.GitLock.realpath(abs(ctx, to_string(p)))
    inside = Enum.any?(allowed_roots(ctx), &(r == &1 or String.starts_with?(r, &1 <> "/")))

    unless inside and ".git" not in Path.split(r),
      do:
        fail(
          "outside",
          "#{what} #{p} is outside this session's folders (topic folder or worktree, dev/sessions/<you>); no symlinks out, no .git"
        )

    r
  end

  # Serialize read-modify-write of one JSON state file across concurrent tool calls on this node.
  @doc false
  def locked(key, fun), do: :global.trans({{__MODULE__, key}, self()}, fun, [node()], :infinity)

  @doc false
  def must_gate(ctx, p), do: get(ctx, p) || fail("no_gate", "no build gate for #{p}; start with hub_spec{op:\"draft\"}")

  @doc false
  def snapshot(ctx, rel, text, sha) do
    f =
      Path.join([
        topic_dir(ctx),
        "build",
        "snapshots",
        "#{SpecText.slugify(Path.basename(rel, ".md"))}-#{String.slice(sha, 0, 12)}.md"
      ])

    unless File.exists?(f),
      do:
        (
          File.mkdir_p!(Path.dirname(f))
          Raw.write!(:workfile, f, text)
        )

    f
  rescue
    _ -> nil
  end

  @doc false
  def read_snap(nil), do: nil

  def read_snap(f),
    do:
      (case File.read(f) do
         {:ok, t} -> t
         _ -> nil
       end)

  # ---------------------------------------------------------- git

  @doc false
  def git(dir, args, input \\ nil) do
    if input do
      tmp = Path.join(System.tmp_dir!(), "pl-git-#{System.unique_integer([:positive])}")
      Raw.write!(:workfile, tmp, input)

      try do
        run_git("sh", ["-c", "git \"$@\" < \"$0\"", tmp | args], dir)
      after
        File.rm(tmp)
      end
    else
      run_git("git", args, dir)
    end
  rescue
    _ -> %{code: 1, stdout: ""}
  end

  # Gate answers run this inside the topic server: a git that hangs (a lock, a slow disk) is killed at the default
  # git timeout (with its OS child) instead of freezing the topic for ever.
  # MuonTrap's port is linked to this caller, so a stray :epipe exit from the port kills the caller, which rescue
  # can't catch. Run the call in a monitored child, as Git.exec_isolated does for the worktree tools.
  defp run_git(cmd, args, dir) do
    ms = Polianka.Config.get(:git_default_ms)

    case Git.exec_isolated(
           fn -> muon_git(cmd, args, dir, ms) end,
           [timeout: ms],
           Git.attempts(args)
         ) do
      %{} = r -> r
      {:ok, msg, code} -> %{code: code, stdout: msg}
      {:error, :timeout} -> %{code: 124, stdout: "git timed out"}
    end
  end

  defp muon_git(cmd, args, dir, ms) do
    case MuonTrap.cmd(cmd, args,
           cd: dir,
           stderr_to_stdout: true,
           env: [{"GIT_OPTIONAL_LOCKS", "0"}],
           timeout: ms
         ) do
      {out, :timeout} -> %{code: 124, stdout: out <> "\ngit timed out"}
      {out, code} -> %{code: code, stdout: out}
    end
  end

  @doc false
  def toplevel(nil), do: nil

  def toplevel(dir) do
    case git(dir, ["rev-parse", "--show-toplevel"]) do
      %{code: 0, stdout: o} ->
        case String.trim(o) do
          "" ->
            nil

          t ->
            # a folder under a home whose .git borrows a dotfiles repo is not a project repo
            if Polianka.Tools.Worktree.Trees.borrowed_git?(t), do: nil, else: resolve(t)
        end

      _ ->
        nil
    end
  end

  defp resolve(t),
    do:
      (case :file.read_link_all(t) do
         {:ok, l} -> to_string(l)
         _ -> t
       end)

  @doc false
  def repo_of(ctx, g), do: (g && g["repo"]) || repo(ctx)

  @doc false
  def head(ctx, g) do
    case git(repo_of(ctx, g), ["rev-parse", "HEAD"]) do
      %{code: 0, stdout: o} -> String.trim(o)
      _ -> ""
    end
  end

  @doc false
  def branch_name(ctx, g) do
    case git(repo_of(ctx, g), ["rev-parse", "--abbrev-ref", "HEAD"]) do
      %{code: 0, stdout: o} ->
        case String.trim(o) do
          b when b in ["", "HEAD"] -> nil
          b -> b
        end

      _ ->
        nil
    end
  end

  # ---------------------------------------------------------- events

  @doc false
  def emit(ctx, type, node, payload, takeaway) do
    f = ctx[:emit] || (&Polianka.Edge.Runtime.HostDeps.emit/4)
    f.(type, node, Map.put_new(payload, "topic", ctx.topic), takeaway && String.slice(takeaway, 0, 200))
    :ok
  end

  @doc false
  def emit_gate(ctx, op, g, node, extra, takeaway) do
    node = node || g["owner"]
    sha = (g["spec"] && g["spec"]["sha"]) || (g["submitted"] && g["submitted"]["sha"])

    emit(
      ctx,
      "build.gate",
      node,
      Map.merge(
        %{"op" => op, "node" => node, "spec_path" => g["spec_path"], "spec_sha" => sha, "state" => g["state"]},
        extra
      ),
      takeaway || "build gate #{op}: #{g["title"] || g["spec_path"]}"
    )
  end

  @doc false
  def new_id(ctx), do: if(ctx[:new_id], do: ctx.new_id.(), else: Polianka.Tools.Id.ulid())

  @doc "Emit `ask.created` for an ask draft; returns the ask id (TS moduleAsk)."
  def create_ask(ctx, draft) do
    id = "a" <> new_id(ctx)

    ask =
      draft
      |> Map.merge(%{
        "id" => id,
        "node" => ctx.session_id,
        "session" => ctx.session_id,
        "status" => "open",
        "created_at" => now(ctx)
      })

    ask = Polianka.Tools.ManagerCards.route(ask, ctx)
    emit(ctx, "ask.created", ctx.session_id, ask, ask["takeaway"])
    id
  end

  @doc false
  def cancel_ask(_ctx, nil, _), do: :ok

  def cancel_ask(ctx, id, reason),
    do: emit(ctx, "ask.cancelled", ctx.session_id, %{"ask" => id, "reason" => reason}, nil)

  @doc false
  def present?(ctx), do: if(ctx[:present], do: ctx.present.() != false, else: true)

  @doc false
  def auto_add(ctx, rel) do
    if ctx[:auto_add] && !ctx[:is_root],
      do: ctx.auto_add.(ctx.session_id, rel, "spec draft #{Path.basename(rel, ".md")}")
  end

  @doc false
  def blank?(s), do: not is_binary(s) or String.trim(s) == ""

  @doc false
  def q(t), do: if(blank?(t), do: "", else: ": \"#{t}\"")

  @doc false
  def fix_n(id) do
    case is_binary(id) && Integer.parse(String.slice(id, 1..-1//1)) do
      {n, ""} -> n
      _ -> 0
    end
  end

  @doc false
  def session_dir_name(ctx, sid) do
    n = (ctx[:session_name] && ctx.session_name.(sid)) || sid
    String.replace(to_string(n), ~r/[^A-Za-z0-9._-]/, "_") |> String.replace(~r/^\./, "_") |> String.slice(0, 64)
  end
end
