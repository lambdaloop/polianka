defmodule Polianka.Broker.Floor do
  @moduledoc """
  The hard floor: the one code bound on host commands (`hub_run_approved`) and write requests.

  Nobody may write the hub's data and state dirs (`:data_dir`, `:live_data_dir`) or read the node cookies
  (`$RELEASE_ROOT/releases/COOKIE`, `~/.erlang.cookie`). A host command naming one of them (as cwd, in
  `paths` or as a path-looking argv word) and a write request reaching into one are refused at once, with
  the reason, and no card is made. Everything else is the topic manager's decision.

  Config `:access_floor` adds entries (a list of paths, `~` allowed). A plain entry covers the path and
  everything below it; a symlink into the floor is the floor.
  """

  @doc "The built-in floor entries (the hub dirs come from config and are always on it)."
  def default, do: ["$RELEASE_ROOT/releases/COOKIE", "~/.erlang.cookie"]

  @doc "The floor entries in force, as written: the built-in ones, the hub dirs and config `:access_floor`."
  def names(opts \\ []), do: opts[:floor] || default() ++ hub_dirs() ++ List.wrap(Polianka.Config.get(:access_floor))

  @doc """
  `:ok`, or `{:floor, why}` when the request names a floor path. `opts`: `:home` (the user's home)
  and `:floor` (entries, replacing the hub dirs and config) for tests.
  """
  def check(%{} = req, opts \\ []) do
    home = opts[:home] || System.user_home!()
    cwd = str(req["cwd"] || req[:cwd])
    entries = entries(home, opts)

    named(req, cwd, home)
    |> Enum.find_value(:ok, fn {what, p} ->
      case hit(p, entries) do
        nil -> nil
        entry -> {:floor, "#{what} #{p} is on the hard floor (#{entry}): hub data and node cookies are off limits"}
      end
    end)
  end

  @doc """
  Like `check/2` for the write scopes of an access request, which may be globs (`dir/**`): refused when the
  scope is on the floor or holds a hub data dir (`/**` does). A scope holding a cookie is fine: the sandbox
  hides the cookies anyway.
  """
  def check_scope(paths, opts \\ []) do
    home = opts[:home] || System.user_home!()
    entries = entries(home, opts)
    data = entries(home, opts, false)

    paths
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.find_value(:ok, fn raw ->
      dir = String.replace(raw, ~r/\/?\*{1,2}$/, "")
      p = expand(if(dir == "", do: "/", else: dir), "/", home)

      on = hit(p, entries) || Enum.find(data, &(hit(&1, [p]) != nil))
      if on, do: {:floor, "#{raw} is on the hard floor (#{on})"}
    end)
  end

  @doc "Why an access card (a map with `op` and its scopes) names the hard floor, or nil."
  def access_refusal(acc) do
    paths =
      case acc["op"] do
        "request" -> scope_paths(acc["add"])
        op when op in ~w(topic_grant start) -> scope_paths(acc["proposed"])
        "project_roots" -> List.wrap(acc["paths"])
        _ -> []
      end

    case check_scope(paths) do
      :ok -> nil
      {:floor, why} -> why
    end
  end

  defp scope_paths(nil), do: []
  defp scope_paths(m), do: List.wrap(m["write"]) ++ List.wrap(m["data_write"])

  @doc "Is the path on the floor? `nil` or the entry that covers it."
  def hit(path, entries) do
    Enum.find_value(entries, fn entry ->
      Enum.find_value(variants(path), fn p ->
        if p == entry or String.starts_with?(p, String.trim_trailing(entry, "/") <> "/"), do: entry
      end)
    end)
  end

  # the path as written and as resolved (a symlink into the floor is the floor)
  defp variants(path) do
    case Polianka.PathSafe.realpath_loose(path) do
      {:ok, real} when real != path -> [path, real]
      _ -> [path]
    end
  end

  # [{what, absolute path}]: cwd, paths, and absolute or relative path-looking argv words
  defp named(req, cwd, home) do
    base = if is_binary(cwd) and Path.type(cwd) == :absolute, do: cwd, else: "/"
    paths = List.wrap(req["paths"] || req[:paths])
    argv = List.wrap(req["argv"] || req[:argv])

    ([{"the working directory", cwd}] ++
       Enum.map(paths, &{"the path", &1}) ++ Enum.flat_map(argv_words(argv), &argv_paths(&1, home)))
    |> Enum.filter(fn {_, p} -> is_binary(p) and p != "" end)
    |> Enum.map(fn {what, p} -> {what, expand(p, base, home)} end)
  end

  # the command itself is not a path to check, and the words after ssh name remote paths
  defp argv_words([cmd | rest]) when is_binary(cmd) do
    if Path.basename(cmd) == "ssh", do: [], else: rest
  end

  defp argv_words(_), do: []

  defp argv_paths(w, _home) when not is_binary(w), do: []

  defp argv_paths(w, home) do
    w = w |> String.split("=", parts: 2) |> List.last()

    cond do
      String.contains?(w, "://") -> []
      String.starts_with?(w, "-") -> []
      w == "~" or String.starts_with?(w, "~/") -> [{"the argument", expand_tilde(w, home)}]
      String.starts_with?(w, "/") or String.contains?(w, "/") -> [{"the argument", w}]
      true -> []
    end
  end

  defp expand(p, base, home), do: p |> expand_tilde(home) |> Path.expand(base)

  defp expand_tilde("~", home), do: home
  defp expand_tilde("~/" <> rest, home), do: Path.join(home, rest)
  defp expand_tilde(p, _home), do: p

  # absolute entries, each also in its resolved form (the home or a hub dir may sit behind a symlink)
  defp entries(home, opts, cookies? \\ true) do
    rel = System.get_env("RELEASE_ROOT")

    raw =
      case Keyword.fetch(opts, :floor) do
        {:ok, list} -> List.wrap(list)
        :error -> hub_dirs() ++ List.wrap(Polianka.Config.get(:access_floor))
      end

    cookies =
      if cookies?,
        do: [
          rel && Path.join(rel, "releases/COOKIE")
          | Enum.map([home | group_homes(home, opts)], &Path.join(&1, ".erlang.cookie"))
        ],
        else: []

    for e <- raw ++ cookies, is_binary(e), e != "", p = Path.expand(expand_tilde(e, home)), uniq: true do
      p
    end
    |> Enum.flat_map(fn p ->
      case Polianka.PathSafe.realpath_loose(p) do
        {:ok, real} when real != p -> [p, real]
        _ -> [p]
      end
    end)
  end

  defp hub_dirs do
    for k <- [:data_dir, :live_data_dir], d = Polianka.Config.get(k), is_binary(d) and d != "", do: Path.expand(d)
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
  Discovers the group homes now, so that no request's check waits for the discovery. The broker calls
  this at start, before it takes requests.
  """
  def warm do
    _ = auto_group_homes(System.user_home!())
    :ok
  end

  defp str(v) when is_binary(v), do: v
  defp str(_), do: nil
end
