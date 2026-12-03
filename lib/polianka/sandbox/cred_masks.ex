defmodule Polianka.Sandbox.CredMasks do
  @moduledoc """
  The named credentials of a sandbox. Each is hidden unless the session holds it (access
  `"credentials"`, granted at spawn or by `hub_access_request {credential: name}`):

    * `ssh`: `~/.ssh` (and the group home's `.ssh`)
    * `github`: `~/.config/gh`, `~/.git-credentials`, `~/.netrc`
    * `gpg`: `~/.gnupg`

  Model logins and the Hugging Face token stay readable. Config `:sandbox_credentials` (a map of
  name to `~`-relative paths) replaces the built-in map.
  """

  @named %{
    "ssh" => ~w(.ssh),
    "github" => ~w(.config/gh .git-credentials .netrc),
    "gpg" => ~w(.gnupg)
  }

  @doc "The credential names and their `~`-relative paths in force."
  def named, do: Polianka.Config.get(:sandbox_credentials) || @named

  @doc "The names of `held` that are real credentials (unknown names dropped)."
  def known(held), do: held |> List.wrap() |> Enum.map(&to_string/1) |> Enum.filter(&Map.has_key?(named(), &1))

  @doc "The paths of the credentials not in `held`, in the home and every group home of `home`."
  def hidden_paths(home, held, opts \\ []) do
    homes = [home | Polianka.Broker.Floor.group_homes(home, opts)]
    keep = known(held)

    for {name, rels} <- named(), name not in keep, h <- homes, r <- rels, uniq: true, do: Path.join(h, r)
  end

  @doc """
  The binds that hide the credentials the session does not hold, and the paths masked. `:cred_masks`
  overrides the list. Directories get a `--perms 0000` tmpfs (EACCES, not an empty folder), files are
  bound to /dev/null; missing paths are skipped.
  """
  def masks(inp, fs) do
    home = inp[:user_home] || System.user_home!()
    held = get_in(inp, [:access, "credentials"]) || []
    paths = inp[:cred_masks] || hidden_paths(home, held, Keyword.take(Map.to_list(inp), [:homes]))

    Enum.reduce(paths, {[], []}, fn p, {b, m} ->
      cond do
        fs.realpath.(p) == nil ->
          {b, m}

        File.dir?(p) ->
          {b ++ [%{op: "tmpfs", dst: p, perms: "0000", why: "credential hidden (hub_access_request to hold it)"}],
           m ++ [p]}

        true ->
          {b ++ [%{op: "ro-bind", src: "/dev/null", dst: p, why: "credential hidden (hub_access_request to hold it)"}],
           m ++ [p]}
      end
    end)
  end
end
