defmodule Polianka.Broker.Floor do
  @moduledoc """
  The hard floor: the one code bound on broker requests (publish, upload, data_delete, jobs).

  A request that names a floor path (as cwd, in `paths` or as a path-looking argv word) is refused at
  request time, with the reason, and no card reaches anyone. Everything above the floor is the
  topic manager's decision (`once` or `deny`), recorded in an `approval.delegated` row.

  The floor (config `:access_floor`, a list of path strings; `nil` = this built-in list):

    * the hub data and state dirs (`:data_dir`, `:live_data_dir`) and the jcode homes (`~/.jcode`)
    * credential stores: `~/.ssh`, `~/.gnupg`, `~/.config` (gh and the rest), `~/.netrc`,
      `~/.git-credentials`, the Hugging Face token file
    * `~` itself (its children are fine), `/`, `/etc`, `/usr`
    * every other user's home (the children of the home's parent dir)
    * the user's group home (`/groups/<group>/home/<user>`) gets every `~` entry too

  A plain entry covers the path and everything below it. `~` and `/` are exact: they cover only
  the directory itself. `<dir>/*` covers every child of `<dir>` except the user's own home.
  """

  @default ~w(~ ~/.ssh ~/.gnupg ~/.jcode ~/.config ~/.netrc ~/.git-credentials ~/.cache/huggingface/token
              ~/.huggingface/token / /etc /usr)
  @exact ["/"]

  @doc "The built-in floor entries."
  def default, do: @default

  @doc "The floor entries in force (config `:access_floor`, else the built-in list), as written."
  def names(opts \\ []), do: opts[:floor] || Polianka.Config.get(:access_floor) || @default

  @doc """
  `:ok`, or `{:floor, why}` when the request names a floor path. `opts`: `:home` (the user's home)
  and `:floor` (entries) override the config, for tests.
  """
  def check(%{} = req, opts \\ []) do
    home = opts[:home] || System.user_home!()
    cwd = str(req["cwd"] || req[:cwd])
    entries = floor_entries(opts[:floor] || Polianka.Config.get(:access_floor) || @default, home, opts)

    named(req, cwd, home)
    |> Enum.find_value(:ok, fn {what, p} ->
      case hit(p, entries) do
        nil -> nil
        entry -> {:floor, "#{what} #{p} is on the hard floor (#{entry})"}
      end
    end)
  end

  @doc """
  Like `check/2` for the write scopes of an access request (`write`, `data_write`, project roots), which
  may be globs: `dir/**` or `dir/*` covers everything below `dir`, so it is refused when any floor entry
  is `dir` or below it (`~/**` reaches `~/.ssh`, `/groups/x/**` reaches another user's home).
  """
  def check_scope(paths, opts \\ []) do
    home = opts[:home] || System.user_home!()
    entries = floor_entries(opts[:floor] || Polianka.Config.get(:access_floor) || @default, home, opts)

    paths
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.find_value(:ok, fn raw ->
      {dir, wide?} = strip_glob(raw)
      p = expand(if(dir == "", do: "/", else: dir), "/", home)

      on = hit(p, entries)
      under = if wide?, do: below(p, entries)

      cond do
        on -> {:floor, "#{raw} is on the hard floor (#{on})"}
        under -> {:floor, "#{raw} reaches the hard floor (#{under})"}
        true -> nil
      end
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

  defp strip_glob(raw) do
    case Regex.run(~r/^(.*?)\/?\*{1,2}$/, raw) do
      [_, dir] -> {dir, true}
      _ -> {raw, false}
    end
  end

  defp below(dir, entries) do
    Enum.find_value(entries, fn {e, _} ->
      if e == dir or dir == "/" or String.starts_with?(e, String.trim_trailing(dir, "/") <> "/"), do: e
    end)
  end

  @doc "Is the path on the floor? `nil` or the entry that covers it."
  def hit(path, entries) do
    Enum.find_value(entries, fn {entry, exact?} ->
      Enum.find_value(variants(path), fn p ->
        if covers?(entry, exact?, p), do: entry
      end)
    end)
  end

  defp covers?(entry, true, p), do: p == entry
  defp covers?(entry, false, p), do: p == entry or String.starts_with?(p, String.trim_trailing(entry, "/") <> "/")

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
      String.starts_with?(w, "/") or String.contains?(w, "/") or w in [".", ".."] -> [{"the argument", w}]
      true -> []
    end
  end

  defp expand(p, base, home), do: p |> expand_tilde(home) |> Path.expand(base)

  defp expand_tilde("~", home), do: home
  defp expand_tilde("~/" <> rest, home), do: Path.join(home, rest)
  defp expand_tilde(p, _home), do: p

  defp floor_entries(entries, home, opts) do
    homes = [home | group_homes(home, opts)]

    for h <- homes,
        e <- List.wrap(entries),
        e = to_string(e),
        e_entry <- one(e, h) do
      e_entry
    end
    |> Kernel.++(hub_dirs(opts))
    |> Kernel.++(Enum.flat_map(homes, &siblings/1))
    |> Enum.uniq()
    |> with_real()
  end

  defp one(e, home) do
    if String.ends_with?(e, "/*"),
      do: children(String.trim_trailing(e, "/*"), home),
      else: [entry(e, home)]
  end

  @doc """
  The user's group homes (`/groups/<group>/home/<user>`): second homes on a shared cluster holding their
  own .ssh, .config and .jcode, so home entries apply to them too. `opts[:homes]` overrides for tests.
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

  defp entry(e, home) do
    p = e |> expand_tilde(home) |> Path.expand()
    {p, p in @exact or e == "~"}
  end

  # an entry also stands for its resolved form (the home or a hub dir may sit behind a symlink)
  defp with_real(entries) do
    Enum.flat_map(entries, fn {p, exact?} = e ->
      case Polianka.PathSafe.realpath_loose(p) do
        {:ok, real} when real != p -> [e, {real, exact?}]
        _ -> [e]
      end
    end)
  end

  defp hub_dirs(opts) do
    if Keyword.has_key?(opts, :floor) do
      []
    else
      for k <- [:data_dir, :live_data_dir],
          d = Polianka.Config.get(k),
          is_binary(d) and d != "",
          do: {Path.expand(d), false}
    end
  end

  # other users' homes: the home's siblings, only when the home sits in a dir of homes (not "/")
  defp siblings(home) do
    parent = Path.dirname(home)
    if parent in ["/", "."], do: [], else: children(parent, home)
  end

  defp children(dir, home) do
    case File.ls(dir) do
      {:ok, names} ->
        for n <- names, p = Path.join(dir, n), p != home, do: {p, false}

      _ ->
        []
    end
  end

  defp str(v) when is_binary(v), do: v
  defp str(_), do: nil
end
