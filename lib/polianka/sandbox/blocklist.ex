defmodule Polianka.Sandbox.Blocklist do
  @moduledoc """
  Live-state blocklist (access review option D): the one list of paths and
  ports no session may touch, enforced by the sandbox (bwrap masks and
  read-only overlays, Landlock `--deny-tcp-connect`), the egress proxy and
  the broker (`run_approved` refuses requests touching it). Spawn lint calls
  `check/1`.

  Two path kinds:

    * `:deny` (never readable or writable inside a sandbox, refused by the
      broker): empty by default (config `deny:`/`extra_deny:`);
    * `:read_only` (readable, never writable): the live data dir
      (`/nvme1/karashchukl/polianka-data`, `$POLIANKA_DATA`, `:data_dir`; it
      holds core.db) and the backup dir (`:backup_dir`,
      `$POLIANKA_BACKUP_DIR`), model logins (jcode
      `auth.json`, `openai-auth.json`, `~/.claude/.credentials.json`), the
      systemd user units (`~/.config/systemd/user`) and the
      `~/.jcode/builds/shared-server` symlink.

  Ports: none by default. Sessions may read the live hub website (8442, the
  tailnet URL, 8452) for UI checks (Lili, 05:29). The epmd/dist ports stay
  denied by `Polianka.Sandbox.deny_tcp/1`, so the node itself is unreachable.
  `ports: [...]` in the config turns a port block back on.

  Config `config :polianka, :blocklist, deny: [...], read_only: [...],
  ports: [...]` replaces a default list (tests point it at temp dirs);
  `extra_deny`/`extra_read_only` add to it. Paths are `~`-expanded against
  `:user_home` (opts) or `$HOME`. Everything is computed per call: no state.
  """

  @live_data "/nvme1/karashchukl/polianka-data"
  @ports []

  @doc "Paths that are masked and refused (`:deny`)."
  def deny(o \\ []) do
    cfg = cfg()
    base = Keyword.get(cfg, :deny, [])
    norm(base ++ Keyword.get(cfg, :extra_deny, []), o)
  end

  @doc "Paths that stay readable but are never writable (`:read_only`)."
  def read_only(o \\ []) do
    cfg = cfg()

    base =
      Keyword.get_lazy(cfg, :read_only, fn ->
        # Login files (~/.jcode/auth.json, ~/.claude/.credentials.json) stay
        # writable: jcode refreshes OAuth tokens in place (temp + rename).
        ~w(~/.config/systemd/user ~/.jcode/builds/shared-server) ++ live_data()
      end)

    norm(base ++ Keyword.get(cfg, :extra_read_only, []), o)
  end

  # Live data and backups: sessions may read them (core.db is WAL, so readers never
  # block the hub writer; Lili 17:20 11-23) but never write them.
  defp live_data do
    [
      @live_data,
      System.get_env("POLIANKA_DATA"),
      Polianka.Config.get(:data_dir),
      Polianka.Config.get(:backup_dir),
      System.get_env("POLIANKA_BACKUP_DIR")
    ]
  end

  @doc "Blocked TCP ports (none by default; config `ports:`)."
  def ports, do: Keyword.get(cfg(), :ports, @ports)

  @doc "Every entry: `%{path, kind, why}`."
  def entries(o \\ []) do
    for(p <- deny(o), do: %{path: p, kind: :deny, why: "live state (data dir / backups)"}) ++
      for(
        p <- read_only(o),
        do: %{
          path: p,
          kind: :read_only,
          why: "live state / config (data dir, backups, systemd units, shared-server): read-only"
        }
      )
  end

  @doc """
  `:ok` or `{:blocked, kind, entry}` for a path: blocked when it lies inside an
  entry, or (for a directory) contains one, since binding or deleting it would
  reach the entry (`contains: false` turns that half off, e.g. for a cwd). The path is realpath-resolved (loosely) before comparison,
  and so are the entries.
  """
  def check(path, o \\ []) when is_binary(path) do
    p = real(Path.expand(path))

    hit =
      Enum.find(entries(o), fn %{path: e} ->
        Enum.any?(Enum.uniq([e, real(e)]), &(inside?(p, &1) or (Keyword.get(o, :contains, true) and inside?(&1, p))))
      end)

    if hit, do: {:blocked, hit.kind, hit.path}, else: :ok
  end

  @doc "Like `check/2` but only `:deny` hits and paths inside a read-only entry count (reading a parent is fine)."
  def check_read(path, o \\ []) when is_binary(path) do
    p = real(Path.expand(path))

    hit =
      Enum.find(entries(o), fn %{path: e, kind: k} ->
        Enum.any?(Enum.uniq([e, real(e)]), &(inside?(p, &1) or (k == :deny and inside?(&1, p))))
      end)

    case hit do
      %{kind: :deny} -> {:blocked, :deny, hit.path}
      _ -> :ok
    end
  end

  @doc "Port token in an argv element (`8442`, `:8442`, `--port=8442`, `localhost:8442/x`)?"
  def port_arg?(arg) when is_binary(arg) do
    Enum.any?(ports(), fn n -> Regex.match?(~r/(^|[:=])#{n}($|\/)/, arg) end)
  end

  @doc """
  Broker check of a request: cwd, paths and every argv element that looks
  like a path (absolute, `~`, or containing `/`, resolved against cwd) must
  pass `check/2`; no argv element may name a live port. `:ok` or
  `{:error, reason}`.
  """
  def check_request(argv, cwd, paths, o \\ []) do
    path_args =
      for a <- argv,
          a != "",
          String.starts_with?(a, ["/", "~", "."]) or String.contains?(a, "/"),
          not url?(a),
          do: Path.expand(strip_flag(a), cwd)

    cands = [{cwd, Keyword.put(o, :contains, false)}] ++ for(c <- paths ++ path_args, do: {c, o})

    case Enum.find_value(cands, fn {c, co} ->
           case check(c, co) do
             {:blocked, k, e} -> {c, k, e}
             :ok -> nil
           end
         end) do
      {c, k, e} ->
        {:error, "touches live state #{e} (#{k}) via #{c}"}

      nil ->
        case Enum.find(argv, &port_arg?/1) do
          nil -> :ok
          a -> {:error, "names a live hub port in #{a} (ports #{Enum.join(ports(), ", ")} are blocked)"}
        end
    end
  end

  defp url?(a), do: Regex.match?(~r/^[a-z][a-z0-9+.-]*:\/\//i, a)
  # --out=/x/y -> /x/y
  defp strip_flag("-" <> _ = a),
    do:
      (case String.split(a, "=", parts: 2) do
         [_, v] -> v
         _ -> a
       end)

  defp strip_flag(a), do: a

  defp cfg, do: Polianka.Config.get(:blocklist)

  defp norm(ps, o) do
    home = o[:user_home] || System.user_home!()

    for p <- ps, is_binary(p), p != "", uniq: true do
      p = if String.starts_with?(p, "~/"), do: Path.join(home, String.slice(p, 2..-1//1)), else: p
      Path.expand(p)
    end
  end

  # realpath of the deepest existing ancestor (callers compare both forms of an entry)
  defp real(p) do
    case Polianka.PathSafe.realpath_loose(p) do
      {:ok, r} -> r
      _ -> p
    end
  end

  defp inside?(p, root), do: Polianka.Guard.Paths.inside?(p, root)
end
