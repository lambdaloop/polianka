defmodule Polianka.Broker.Masks do
  @moduledoc """
  The paths a sandboxed host command cannot read: the files that give control of the hub itself. A run
  binds `/dev/null` over each mask that exists (`Polianka.Broker.Confine.bwrap_argv/2`), so the command
  sees an empty file. Naming a mask refuses nothing: hub data is reached through the approval path (a card,
  a topic grant) and every write there is backed up first (`Polianka.Broker.Safeguard`).

  The built-in masks (`default/0`) are the node cookies (`$RELEASE_ROOT/releases/COOKIE` and each home's
  `.erlang.cookie`), the node env file (`<data_dir>/node.env`) and the control sockets (`jcode*.sock` in
  `$XDG_RUNTIME_DIR`). Config `:access_masks` adds to that list (a list of paths, `~` and globs allowed); it
  cannot remove a built-in mask.
  A manager's `once_lift` answer drops the masks for that one run only (`lift_masks` on the record).
  """

  @doc "The built-in masks, as written (`$RELEASE_ROOT`, `~`, `<data_dir>` and globs are expanded by `resolve/1`)."
  def default do
    [
      "$RELEASE_ROOT/releases/COOKIE",
      "~/.erlang.cookie",
      "<data_dir>/node.env",
      "$XDG_RUNTIME_DIR/jcode*.sock"
    ]
  end

  @doc "The masks in force, as written: the built-in ones plus config `:access_masks` (or `opts[:masks]`)."
  def names(opts \\ []),
    do: Enum.uniq(default() ++ List.wrap(opts[:masks] || Polianka.Config.get(:access_masks)))

  @doc """
  The existing absolute paths to mask for a run, each also in its resolved form (a symlink into a mask is
  the mask). Only paths that exist are returned: bwrap cannot bind over a missing path.
  `opts`: `:home` (the user's home), `:masks` (extra entries, in place of the config's) and `:homes` (group homes).
  """
  def resolve(opts \\ []) do
    home = opts[:home] || System.user_home!()
    homes = [home | group_homes(home, opts)]

    names(opts)
    |> List.wrap()
    |> Enum.flat_map(&expand_entry(&1, home, homes))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn p -> [p | realpath(p)] end)
    |> Enum.uniq()
    |> Enum.filter(&File.exists?/1)
  end

  defp expand_entry(entry, home, homes) when is_binary(entry) do
    rel = System.get_env("RELEASE_ROOT")
    runtime = System.get_env("XDG_RUNTIME_DIR")
    data = for k <- [:data_dir], d = Polianka.Config.get(k), is_binary(d) and d != "", do: Path.expand(d)

    cond do
      String.starts_with?(entry, "$RELEASE_ROOT") ->
        if rel, do: [String.replace_prefix(entry, "$RELEASE_ROOT", rel)], else: []

      String.starts_with?(entry, "$XDG_RUNTIME_DIR") ->
        if runtime, do: Path.wildcard(String.replace_prefix(entry, "$XDG_RUNTIME_DIR", runtime)), else: []

      String.starts_with?(entry, "<data_dir>") ->
        Enum.map(data, &String.replace_prefix(entry, "<data_dir>", &1))

      # the cookie of each home, the user's and the group homes' (`~/.erlang.cookie` is the first)
      entry == "~/.erlang.cookie" ->
        Enum.map(homes, &Path.join(&1, ".erlang.cookie"))

      true ->
        expanded = entry |> expand_tilde(home) |> Path.expand()
        if String.contains?(expanded, "*"), do: Path.wildcard(expanded), else: [expanded]
    end
  end

  defp expand_entry(_entry, _home, _homes), do: []

  defp expand_tilde("~", home), do: home
  defp expand_tilde("~/" <> rest, home), do: Path.join(home, rest)
  defp expand_tilde(p, _home), do: p

  defp realpath(p) do
    case Polianka.PathSafe.realpath_loose(p) do
      {:ok, real} when real != p -> [real]
      _ -> []
    end
  end

  @doc """
  The user's group homes (`/groups/<group>/home/<user>`): second homes on a shared cluster holding their
  own .ssh, .config and .jcode. `opts[:homes]` overrides for tests.
  """
  def group_homes(home, opts \\ []) do
    case Keyword.fetch(opts, :homes) do
      {:ok, homes} -> homes |> List.wrap() |> Enum.reject(&(&1 == home))
      :error -> auto_group_homes(home)
    end
  end

  # The /groups glob is slow on a cold NFS (seconds under load), so one discovery runs per home per VM:
  # concurrent first callers wait on the lock for it instead of each globbing /groups themselves. The wait
  # is bounded: when the lock is still held after the retries, the caller globs itself rather than block.
  @group_home_lock_retries 200

  defp auto_group_homes(home) do
    key = {__MODULE__, :group_homes, home}

    case :persistent_term.get(key, :none) do
      :none ->
        case :global.trans({key, self()}, fn -> discover_group_homes(home, key) end, [node()], @group_home_lock_retries) do
          :aborted -> discover_group_homes(home, key)
          found -> found
        end

      found ->
        found
    end
  end

  defp discover_group_homes(home, key) do
    case :persistent_term.get(key, :none) do
      :none ->
        user = System.get_env("USER") || home |> Path.basename() |> String.split("@") |> hd()
        found = for d <- Path.wildcard("/groups/*/home/" <> user), File.dir?(d), d != home, do: d
        :persistent_term.put(key, found)
        found

      found ->
        found
    end
  end

  @doc """
  Discovers the group homes now, so that no run's sandbox waits for the discovery. The broker calls this at
  start, before it takes requests.
  """
  def warm do
    _ = auto_group_homes(System.user_home!())
    :ok
  end
end
