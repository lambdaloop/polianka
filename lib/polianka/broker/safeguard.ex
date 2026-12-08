defmodule Polianka.Broker.Safeguard do
  @moduledoc """
  The checks around an approved broker command, so a manager's `once` is never the only protection.

    * `masked/2` (request time): an upload that would send a credential file is refused. A source
      that is, holds or links to a masked path (`Polianka.Sandbox.CredMasks`) or a key file by name
      (`id_rsa`, `.netrc`, ...) names it in the refusal.
    * `before/2` (just before the command runs): a force push, a branch delete on the remote or a
      `git branch -D` first saves the branch tip under `refs/polianka-backup/<ts>/<branch>` in the
      repo, so `git branch <name> <ref>` brings it back. When the backup cannot be made the
      command does not run. The returned record goes into the audit row.
    * `before/2` also copies each hub database a command names (`*.db` under `:data_dir` or
      `:live_data_dir`, in its argv or paths) with `VACUUM INTO` into `<hub dir>/backups/pre-write/`
      before it runs. The copy is read-only on the source, so the hub writer's busy timeout is not hit,
      and an existing copy path is never overwritten. A failed copy refuses the run.
  """
  alias Polianka.Broker.{Check, GitState, PushArgs}
  alias Polianka.Sandbox.CredMasks

  @cred_names ~w(.netrc .git-credentials id_rsa id_ed25519 id_ecdsa id_dsa .pgpass)
  @scan_cap 500_000

  @doc """
  `nil`, or the refusal for the first masked file found under any of `sources` (host paths). Options:
  `:home`, `:masks` (override the mask paths, for tests).
  """
  def masked(sources, opts \\ []) do
    home = opts[:home] || System.user_home!()
    {_binds, paths} = CredMasks.masks(%{user_home: home, cred_masks: opts[:masks]}, %{realpath: & &1})
    masks = Enum.uniq(paths ++ Enum.map(paths, &real/1))

    Enum.find_value(sources, fn s ->
      case scan(s, masks, 0) do
        {:bad, p} -> "refused: upload would send #{p}, which is a masked credential file"
        _ -> nil
      end
    end)
  end

  defp scan(_path, _masks, n) when n >= @scan_cap, do: {:ok, n}

  defp scan(path, masks, n) do
    st = File.lstat(path)

    cond do
      bad?(path, st, masks) -> {:bad, path}
      match?({:ok, %{type: :directory}}, st) -> scan_children(path, masks, n + 1)
      true -> {:ok, n + 1}
    end
  end

  defp scan_children(path, masks, n) do
    case File.ls(path) do
      {:ok, names} ->
        Enum.reduce_while(names, {:ok, n}, fn name, {:ok, n} ->
          case scan(Path.join(path, name), masks, n) do
            {:bad, _} = bad -> {:halt, bad}
            ok -> {:cont, ok}
          end
        end)

      _ ->
        {:ok, n}
    end
  end

  # a link counts through its target: sending the link would send the credential on scp -r and rsync -L
  defp bad?(path, st, masks) do
    targets = if match?({:ok, %{type: :symlink}}, st), do: [path, real(path)], else: [path]
    Path.basename(path) in @cred_names or Enum.any?(targets, fn t -> Enum.any?(masks, &Check.inside?(t, &1)) end)
  end

  defp real(p) do
    case Polianka.PathSafe.realpath_loose(p) do
      {:ok, r} -> r
      _ -> p
    end
  end

  @doc """
  Back up the branch tips a destructive publish is about to overwrite or delete. `rec` is the
  broker record (`"argv"`, `"cwd"`, `"class"`). `%{}` when nothing needs a backup, else
  `%{"backups" => [%{"branch", "ref", "sha"}]}` and, when a ref could not be written, `"error"`;
  `%{"db_backups" => [%{"db", "copy", "bytes"}]}` for each hub database copied first.
  Options: `:git` (a `Polianka.Broker.GitState` runner), `:now` (a DateTime), `:vacuum` (a
  `fn db, copy -> {:ok, bytes} | {:error, text} end` for tests).
  """
  def before(rec, opts \\ []) do
    db = db_backups(rec, opts)
    if db["error"], do: db, else: Map.merge(git_before(rec, opts), db)
  end

  defp git_before(%{"class" => "publish", "argv" => argv, "cwd" => dir}, opts) do
    case PushArgs.parse(argv) do
      %{kind: :push, force?: f, delete?: d} = a when f or d -> backup(a, dir, opts)
      %{kind: :branch, delete?: true} = a -> backup(a, dir, opts)
      _ -> %{}
    end
  end

  defp git_before(_rec, _opts), do: %{}

  @db_backup_timeout 900_000
  @vacuum_py ~S"""
  import sqlite3, sys
  c = sqlite3.connect(sys.argv[1], timeout=30)
  c.execute("VACUUM INTO '" + sys.argv[2].replace("'", "''") + "'")
  c.close()
  """

  defp db_backups(rec, opts) do
    ts = Calendar.strftime(opts[:now] || DateTime.utc_now(), "%Y%m%dT%H%M%SZ")

    rec
    |> hub_databases()
    |> Enum.reduce_while(%{"db_backups" => []}, fn {db, root}, acc ->
      case db_copy(db, root, ts, opts) do
        {:ok, rec} -> {:cont, Map.update!(acc, "db_backups", &(&1 ++ [rec]))}
        {:error, text} -> {:halt, %{"error" => "backup of #{db} failed: #{text}"}}
      end
    end)
    |> then(fn acc -> if acc["db_backups"] == [] and not Map.has_key?(acc, "error"), do: %{}, else: acc end)
  end

  # the hub databases a command names: `*.db` files under a hub dir (not in its backups dir), in argv or paths
  defp hub_databases(rec) do
    dirs = hub_dirs()
    cwd = rec["cwd"] || "/"

    words = List.wrap(rec["paths"]) ++ Enum.filter(List.wrap(rec["argv"]), &is_binary/1)

    words
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Path.expand(&1, cwd))
    |> Enum.filter(&String.ends_with?(&1, ".db"))
    |> Enum.uniq()
    |> Enum.flat_map(&hub_database(&1, dirs))
  end

  defp hub_database(db, dirs) do
    case Enum.find(dirs, &under?(db, &1)) do
      nil -> []
      root -> if under?(db, Path.join(root, "backups")) or not File.regular?(db), do: [], else: [{db, root}]
    end
  end

  defp db_copy(db, root, ts, opts) do
    dir = Path.join([root, "backups", "pre-write"])
    copy = Path.join(dir, "#{ts}-#{Path.basename(db)}")

    if File.exists?(copy) do
      {:error, "#{copy} already exists"}
    else
      with :ok <- mkdir(dir),
           {:ok, bytes} <- vacuum(db, copy, opts) do
        {:ok, %{"db" => db, "copy" => copy, "bytes" => bytes}}
      end
    end
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, "mkdir #{dir}: #{inspect(reason)}"}
    end
  end

  defp vacuum(db, copy, opts) do
    case Keyword.get(opts, :vacuum) do
      f when is_function(f, 2) ->
        f.(db, copy)

      nil ->
        task =
          Task.async(fn -> System.cmd("python3", ["-c", @vacuum_py, db, copy], stderr_to_stdout: true, env: []) end)

        case Task.yield(task, @db_backup_timeout) || Task.shutdown(task, :brutal_kill) do
          {:ok, {_, 0}} -> {:ok, File.stat!(copy).size}
          {:ok, {out, code}} -> {:error, "exit #{code}: #{String.slice(out, 0, 300)}"}
          _ -> {:error, "timed out after #{div(@db_backup_timeout, 1000)} s"}
        end
    end
  end

  defp under?(path, dir), do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  defp hub_dirs do
    for k <- [:data_dir, :live_data_dir], d = Polianka.Config.get(k), is_binary(d) and d != "", do: Path.expand(d)
  end

  defp backup(a, dir, opts) do
    git = opts[:git] || (&GitState.run/2)
    ts = Calendar.strftime(opts[:now] || DateTime.utc_now(), "%Y%m%dT%H%M%SZ")

    a.branches
    |> Enum.map(&resolve(&1, dir, git))
    |> Enum.reduce_while(%{"backups" => []}, fn branch, acc ->
      case save(a, branch, ts, dir, git) do
        {:ok, nil} -> {:cont, acc}
        {:ok, rec} -> {:cont, Map.update!(acc, "backups", &(&1 ++ [rec]))}
        {:error, text} -> {:halt, Map.put(acc, "error", "backup of #{branch} failed: #{text}")}
      end
    end)
  end

  defp resolve(:current, dir, git) do
    case git.(dir, ["rev-parse", "--abbrev-ref", "HEAD"]) do
      {:ok, out} -> String.trim(out)
      _ -> "HEAD"
    end
  end

  defp resolve(name, _dir, _git), do: name

  defp save(a, branch, ts, dir, git) do
    case tip(a, branch, dir, git) do
      nil ->
        {:ok, nil}

      sha ->
        ref = "refs/polianka-backup/#{ts}/#{branch}"

        case git.(dir, ["update-ref", ref, sha]) do
          {:ok, _} -> {:ok, %{"branch" => branch, "ref" => ref, "sha" => sha}}
          {:error, e} -> {:error, inspect(e)}
        end
    end
  end

  # the remote's tip as last fetched (refreshed first, best effort), else the local branch
  defp tip(%{kind: :push, remote: remote}, branch, dir, git) do
    tracking = "refs/remotes/#{remote}/#{branch}"

    if not String.contains?(remote, ["/", ":"]),
      do: git.(dir, ["fetch", "--quiet", remote, "+refs/heads/#{branch}:#{tracking}"])

    rev(git, dir, tracking) || rev(git, dir, "refs/heads/#{branch}")
  end

  defp tip(_, branch, dir, git), do: rev(git, dir, "refs/heads/#{branch}")

  defp rev(git, dir, ref) do
    case git.(dir, ["rev-parse", "--verify", "-q", ref]) do
      {:ok, out} -> String.trim(out)
      _ -> nil
    end
  end
end
