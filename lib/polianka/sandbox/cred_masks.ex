defmodule Polianka.Sandbox.CredMasks do
  @moduledoc """
  The credential masks of a sandbox: the binds that hide the user's keys inside it, and the paths masked.
  """

  @doc """
  Credentials hidden inside the sandbox so `git push` (and other uploads that
  need the user's keys) fail until the broker runs them (docs/approvals.md).
  `:cred_masks` overrides the list; default: ~/.ssh, ~/.config/gh,
  ~/.git-credentials, ~/.netrc of `:user_home` (default $HOME). Directories
  get a `--perms 0000` tmpfs (EACCES, not an empty folder), files are bound to /dev/null.
  """
  def masks(inp, fs) do
    home = inp[:user_home] || System.user_home!()
    paths = inp[:cred_masks] || Enum.map(~w(.ssh .config/gh .git-credentials .netrc), &Path.join(home, &1))

    Enum.reduce(paths, {[], []}, fn p, {b, m} ->
      cond do
        fs.realpath.(p) == nil ->
          {b, m}

        File.dir?(p) ->
          {b ++ [%{op: "tmpfs", dst: p, perms: "0000", why: "credentials masked (push via broker, EACCES)"}], m ++ [p]}

        true ->
          {b ++ [%{op: "ro-bind", src: "/dev/null", dst: p, why: "credentials masked (push via broker)"}], m ++ [p]}
      end
    end)
  end
end
