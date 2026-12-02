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
  `%{"backups" => [%{"branch", "ref", "sha"}]}` and, when a ref could not be written, `"error"`.
  Options: `:git` (a `Polianka.Broker.GitState` runner), `:now` (a DateTime).
  """
  def before(rec, opts \\ [])

  def before(%{"class" => "publish", "argv" => argv, "cwd" => dir}, opts) do
    case PushArgs.parse(argv) do
      %{kind: :push, force?: f, delete?: d} = a when f or d -> backup(a, dir, opts)
      %{kind: :branch, delete?: true} = a -> backup(a, dir, opts)
      _ -> %{}
    end
  end

  def before(_rec, _opts), do: %{}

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
