defmodule Polianka.Broker.Remote do
  @moduledoc false
  # Remote names for publish and upload requests: the git remote url and the upload destination host.

  @doc """
  G15 (TS guards upload class): the destination host of an upload argv, or nil. The last
  non-flag argument that names a remote wins: `user@host:path` / `host:path` (scp, rsync),
  a `scheme://host/...` url (curl -T, rclone, aws s3 cp, gsutil), or `hf upload <repo>`.
  """
  def upload_dest(argv) when is_list(argv) do
    args = Enum.reject(argv, &String.starts_with?(&1, "-"))

    hf =
      case args do
        [c, "upload", repo | _] when c in ["hf", "huggingface-cli"] -> "huggingface.co/" <> repo
        _ -> nil
      end

    hf ||
      args
      |> Enum.drop(1)
      |> Enum.reverse()
      |> Enum.find_value(&remote_host/1)
  end

  def upload_dest(_), do: nil

  defp remote_host(a) do
    cond do
      m = Regex.run(~r{^([a-z][a-z0-9+.-]*)://([^/\s]+)}i, a) ->
        [_, sch, host] = m
        String.downcase(sch) <> "://" <> host

      m = Regex.run(~r{^(?:[^@/:\s]+@)?([A-Za-z0-9][A-Za-z0-9.-]*):(?!//)}, a) ->
        Enum.at(m, 1)

      true ->
        nil
    end
  end

  def remote_url(argv, cwd) do
    remote =
      case Enum.drop_while(argv, &(&1 != "push")) do
        ["push" | rest] -> Enum.find(rest, &(not String.starts_with?(&1, "-"))) || "origin"
        _ -> "origin"
      end

    # read-only lookups, bounded (audit R5): a hung git (NFS) costs the broker at most 2x the
    # timeout and falls back to the repo path, never an unbounded stall
    ms = Polianka.Config.get(:broker_git_ms)

    git = fn args ->
      case Polianka.Worktrees.Git.run(cwd, args, timeout: ms) do
        {:ok, o} -> String.trim(o)
        _ -> nil
      end
    end

    if String.contains?(remote, ["/", ":"]),
      do: remote,
      else: git.(["remote", "get-url", remote]) || git.(["rev-parse", "--show-toplevel"]) || cwd
  rescue
    _ -> cwd
  end
end
