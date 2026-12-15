defmodule Polianka.ProjectRoots do
  @moduledoc """
  Project roots (access review option C): folders Lili approves once per topic
  (`settings.project_roots`: `[%{"path", "by", "at"}]`, only `by: "human"` entries count).

  Inside an approved root, routine work no longer needs her:

  * `hub_access_request` for writes/commit inside the roots is allowed at once, card-less,
    recorded with `by: "auto (project root)"`.
  * `hub_approve` answers routine cards inside the roots without a delegation window.
  * `hub_worktree` may make worktrees of sibling repos inside the roots.
  * actions (deploy, hot-reload) with a standing action grant run without a card
    (`Polianka.Actions.Server`, unchanged); without a grant they stay Lili's card.

  Always Lili's (irreversible or leaving the machine): push/publish, upload, data delete,
  data_write areas, live state (`blocked?/1`), actions declared `approve: "ask"`, jobs/job
  hosts and network widening. Network off -> on stays hers: it is the upload channel, so a
  root cannot imply it.

  The edge has no core projection, so the edge-side readers (`for_topic/1`, actions,
  worktrees) use a small JSON projection (`record/2`), like `Polianka.Broker.Grants`.
  """
  alias Polianka.PathSafe

  @auto_by "auto (project root)"
  def auto_by, do: @auto_by

  @doc "Suggested roots for a topic (shown in settings until approved): config `project_root_suggestions` (name => paths)."
  def suggestion(name) do
    case Polianka.Config.get(:project_root_suggestions) do
      %{} = m -> m |> Map.get(name, []) |> List.wrap() |> Enum.filter(&is_binary/1)
      _ -> []
    end
  end

  @doc "Suggested roots: the topic's own folder (always, when valid) plus the name's known repos."
  def suggestion(name, folder) do
    own = with f when is_binary(f) <- folder, {:ok, p} <- validate(f), do: [p], else: (_ -> [])
    Enum.uniq(own ++ suggestion(name))
  end

  # ------------------------------------------------------------------ settings

  @doc "Approved root paths from topic settings (Lili's entries only, valid paths only)."
  def paths(settings) when is_map(settings) do
    for e <- List.wrap(settings["project_roots"]),
        is_map(e),
        e["by"] == "human",
        {:ok, p} <- [validate(e["path"])],
        uniq: true,
        do: p
  end

  def paths(_), do: []

  @doc "A path Lili may approve as a root: absolute, normalised, no `..`, at least 3 levels deep, not live state."
  def validate(p) when is_binary(p) do
    p = String.trim(p)

    cond do
      not String.starts_with?(p, "/") ->
        {:error, "a root is an absolute path"}

      PathSafe.dotdot?(p) or String.contains?(p, ["*", "?", "[", "{"]) ->
        {:error, "no .. or wildcards in a root"}

      true ->
        n = Path.expand(p)

        cond do
          length(Path.split(n)) < 4 ->
            {:error, "#{n} is too wide for a project root"}

          n == Path.expand(System.user_home() || "/nonexistent") ->
            {:error, "the home folder is too wide for a project root"}

          blocked?(n) or Enum.any?(blocklist(), &PathSafe.under?(&1, n)) ->
            {:error, "#{n} holds live state (core.db, auth, builds): never a project root"}

          true ->
            {:ok, n}
        end
    end
  end

  def validate(_), do: {:error, "path required"}

  @doc "The settings list after approving `path` (by Lili, at `at`); replaces an existing entry."
  def add(list, path, at) do
    with {:ok, p} <- validate(path) do
      keep = Enum.reject(List.wrap(list), &(is_map(&1) and &1["path"] == p))
      {:ok, keep ++ [%{"path" => p, "by" => "human", "at" => at}]}
    end
  end

  @doc "The settings list without `path`."
  def remove(list, path), do: Enum.reject(List.wrap(list), &(is_map(&1) and &1["path"] == path))

  # ------------------------------------------------------------------ checks

  @doc "`path` (absolute, normalised) lies inside one of `roots` and is not live state."
  def inside?(path, roots) when is_binary(path) do
    not PathSafe.dotdot?(path) and String.starts_with?(path, "/") and not blocked?(Path.expand(path)) and
      Enum.any?(roots, &PathSafe.under?(Path.expand(path), &1))
  end

  def inside?(_, _), do: false

  @doc "A write glob resolved against `base`: its literal prefix (up to the first wildcard)."
  def glob_dir(g, base) do
    lit = g |> String.split(~r/[*?\[{]/, parts: 2) |> hd() |> String.trim_trailing("/")
    lit = String.replace_prefix(lit, "./", "")
    # `/**` and `/*` have an empty literal prefix: that is the filesystem root, never the base
    lit = if lit == "" and String.starts_with?(g, "/"), do: "/", else: lit

    cond do
      PathSafe.dotdot?(g) -> nil
      # home-relative globs are not resolved here: nil is outside every root
      String.starts_with?(g, "~") -> nil
      String.starts_with?(lit, "/") -> Path.expand(lit)
      is_binary(base) and String.starts_with?(base, "/") -> Path.expand(lit, base)
      true -> nil
    end
  end

  @doc """
  Is an access delta (`hub_access_request` add: write, data_write, commit, jobs, job_hosts,
  network) routine inside `roots`? `{:ok, why}` or `{:error, why}`. `base` resolves relative globs.

  A root's git internals (`<root>/.git/**`) count as inside only with `commit: true` (the delta's
  or `opts[:commit]`, the session's current access). Worktree dirs (`<root>/dev/worktrees/**`,
  `<base>/dev/worktrees/**`) count as inside the topic's roots.
  Network widening stays Lili's: package registries are reachable without it (the egress
  proxy's defaults, `Polianka.Egress.Policy.registry_hosts/0`).
  """
  def routine_add(add, roots, base, opts \\ []) do
    writes = List.wrap(add["write"])
    commit = add["commit"] == true or opts[:commit] == true
    wt_only = writes != [] and Enum.all?(writes, &worktree_dir?(glob_dir(&1, base), roots, base))

    cond do
      roots == [] and not wt_only ->
        {:error, "no approved project root"}

      List.wrap(add["data_write"]) != [] ->
        {:error, "data areas stay Lili's"}

      add["network"] not in [nil, "off"] ->
        {:error, "network widening stays Lili's"}

      add["jobs"] == true or List.wrap(add["job_hosts"]) != [] ->
        {:error, "jobs stay Lili's"}

      (bad = Enum.reject(writes, &rooted?(glob_dir(&1, base), roots, base, commit))) != [] ->
        {:error,
         "#{hd(bad)} is outside the approved project roots#{if git?(glob_dir(hd(bad), base)), do: " (git internals need commit)", else: ""}"}

      roots == [] ->
        {:ok, "inside the topic's worktree dirs"}

      true ->
        {:ok, "inside approved project roots #{Enum.join(roots, ", ")}"}
    end
  end

  @doc "A whole access profile (a start card's proposed access) is routine inside `roots`."
  def routine_access(acc, roots, base, opts \\ []) do
    acc = if is_map(acc), do: acc, else: %{}
    routine_add(Map.take(acc, ~w(write data_write jobs job_hosts network commit)), roots, base, opts)
  end

  @doc "`dir` is inside a root (git internals only with `commit`) or a topic worktree dir."
  def rooted?(dir, roots, base, commit \\ true)

  def rooted?(dir, roots, base, commit) when is_binary(dir) do
    worktree_dir?(dir, roots, base) or (inside?(dir, roots) and (commit or not git?(dir)))
  end

  def rooted?(_, _, _, _), do: false

  @doc "Worktree dirs: `<root>/dev/worktrees/**` of each root and `<base>/dev/worktrees/**` of the topic folder."
  def worktree_dir?(dir, roots, base) when is_binary(dir) do
    b = if is_binary(base) and String.starts_with?(base, "/"), do: [Path.expand(base)], else: []
    wts = Enum.map(roots ++ b, &Path.join(&1, "dev/worktrees"))

    not PathSafe.dotdot?(dir) and String.starts_with?(dir, "/") and not blocked?(Path.expand(dir)) and
      Enum.any?(wts, &PathSafe.under?(Path.expand(dir), &1))
  end

  def worktree_dir?(_, _, _), do: false

  defp git?(dir) when is_binary(dir), do: Regex.match?(~r{(^|/)\.git(/|$)}, dir)
  defp git?(_), do: false

  # ------------------------------------------------------------------ live state (option D adapter)

  @doc "Live state a root never covers. Uses `Polianka.Access.blocked?/1` when that module exists."
  def blocked?(p) when is_binary(p) do
    mod = Polianka.Access

    if Code.ensure_loaded?(mod) and function_exported?(mod, :blocked?, 1) do
      apply(mod, :blocked?, [p]) == true
    else
      Enum.any?(blocklist(), &PathSafe.under?(p, &1)) or Path.basename(p) in ~w(core.db auth.json)
    end
  end

  def blocked?(_), do: true

  @doc false
  def blocklist do
    home = System.user_home() || "/nonexistent"
    data = Polianka.Config.get(:live_data_dir)

    [
      data,
      Path.join(home, ".jcode/builds"),
      Path.join(home, ".local/state/polianka"),
      Path.join(home, ".config/systemd")
    ]
  end

  # ------------------------------------------------------------------ edge projection

  @doc "Default edge projection file (`<data_dir>/project_roots.json`)."
  def path do
    dir = Polianka.Config.get(:data_dir) || Path.join(System.tmp_dir!(), "polianka")
    Path.join(dir, "project_roots.json")
  end

  @doc """
  Record a topic's settings list in the edge projection (atomic, under a global lock). Returns the map, or
  `{:error, reason}` when the row could not be written.
  """
  def record(topic, list, file \\ path()) when is_binary(topic) do
    :global.trans({{__MODULE__, file}, self()}, fn ->
      m = Map.put(load(file), topic, List.wrap(list))

      case Polianka.Persist.put(:project_roots, file, m) do
        :ok -> m
        {:error, _} = e -> e
      end
    end)
  end

  @doc "Approved root paths for `topic` from the edge projection."
  def for_topic(topic, file \\ path()), do: paths(%{"project_roots" => load(file)[topic]})

  @doc "The approved roots of every topic, each once (the periodic prune looks for repos in all of them)."
  def all_paths(file \\ path()) do
    case load(file) do
      topics when is_map(topics) ->
        topics |> Map.values() |> Enum.flat_map(&paths(%{"project_roots" => &1})) |> Enum.uniq()

      _ ->
        []
    end
  end

  @doc false
  def load(file) do
    Polianka.Persist.get(:project_roots, file)
  end
end
