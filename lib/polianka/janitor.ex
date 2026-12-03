defmodule Polianka.Janitor do
  @moduledoc """
  Housekeeping for the deployment's `var/` tree (spec 22). `sweep/1` is a pure function over
  a directory, so it is tested on temp dirs; the GenServer only runs it once a day.

    * `var/tmp/<area>/<date>/`: an entry (a date dir, or a loose file) older than `tmp_days` goes.
      `tmp_path/2` makes the path for new scratch work.
    * `var/releases`: the newest `keep_releases` dirs stay (`current` and symlinks are never touched).
    * `var/build/<name>`: removed once its worktree (`<worktrees>/<name>`) is gone. Skipped when
      no worktrees dir is known.
    * `var/log` and `var/parity`: entries older than `log_days` go.

  `apply: false` only reports. Everything stays under `root`; symlinks are unlinked, never followed.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:root, :worktrees]
    defstruct [:root, :worktrees]
  end

  require Logger

  @day 86_400
  @doc "Scratch dir for `area` today: `<root>/tmp/<area>/<yyyy-mm-dd>`, created."
  def tmp_path(root, area, date \\ Date.utc_today()) do
    p = Path.join([root, "tmp", area, Date.to_iso8601(date)])
    File.mkdir_p!(p)
    p
  end

  @doc "Returns `%{deleted: [path], kept_releases: n}`; deletes only when `apply: true` (default)."
  def sweep(opts) do
    root = Keyword.fetch!(opts, :root)
    now = Keyword.get(opts, :now, System.os_time(:second))
    keep = Keyword.get(opts, :keep_releases, 10)
    tmp_days = Keyword.get(opts, :tmp_days, 7)
    log_days = Keyword.get(opts, :log_days, 7)

    tmp = for area <- subdirs(Path.join(root, "tmp")), p <- old(area, tmp_days, now), do: p
    logs = old(Path.join(root, "log"), log_days, now) ++ old(Path.join(root, "parity"), log_days, now)

    all =
      Enum.filter(tmp ++ old_releases(root, keep) ++ orphan_builds(root, opts[:worktrees]) ++ logs, &inside?(&1, root))

    if Keyword.get(opts, :apply, true), do: Enum.each(all, &remove/1)
    %{deleted: all, kept_releases: min(keep, length(entries(Path.join(root, "releases"))))}
  end

  defp old(dir, days, now) do
    for {p, m} <- entries(dir), now - m > days * @day, do: p
  end

  defp old_releases(root, keep) do
    dir = Path.join(root, "releases")
    all = entries(dir)
    # the release `current` runs and the one `current.prev` rolls back to stay, however old
    pinned = for {p, _} <- all, symlink?(p), t <- [link_target(p)], t, do: t

    all
    |> Enum.reject(fn {p, _} -> Path.basename(p) == "current" or symlink?(p) end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.drop(keep)
    |> Enum.map(&elem(&1, 0))
    |> Enum.reject(&(Path.expand(&1) in pinned or Polianka.TopicNode.Flock.held?(Path.join(&1, ".in-use"))))
  end

  defp orphan_builds(root, wt) do
    if wt && File.dir?(wt) do
      for {p, _} <- entries(Path.join(root, "build")), not File.exists?(Path.join(wt, Path.basename(p))), do: p
    else
      []
    end
  end

  defp entries(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        for n <- names, p = Path.join(dir, n), {:ok, st} <- [File.lstat(p, time: :posix)], do: {p, st.mtime}

      _ ->
        []
    end
  end

  defp subdirs(dir), do: for({p, _} <- entries(dir), File.dir?(p) and not symlink?(p), do: p)

  defp link_target(p) do
    case File.read_link(p) do
      {:ok, t} -> Path.expand(t, Path.dirname(p))
      _ -> nil
    end
  end

  defp symlink?(p), do: match?({:ok, %{type: :symlink}}, File.lstat(p))
  defp inside?(p, root), do: String.starts_with?(Path.expand(p), Path.expand(root) <> "/")

  defp remove(p) do
    if symlink?(p), do: File.rm(p), else: File.rm_rf(p)
  end

  # --- server ---
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)
  # the pre-struct state was the start_link opts keyword list
  defp migrate(opts) when is_list(opts), do: %State{root: opts[:root], worktrees: opts[:worktrees]}

  @impl true
  def init(opts) do
    Process.send_after(self(), :sweep, Keyword.get(opts, :first_ms, 300_000))
    {:ok, %State{root: opts[:root], worktrees: opts[:worktrees]}}
  end

  @impl true
  def handle_info(:sweep, st) do
    cfg = Polianka.Config

    o = [
      root: st.root || Path.expand("var"),
      tmp_days: cfg.get(:janitor_tmp_days),
      log_days: cfg.get(:janitor_log_days),
      keep_releases: cfg.get(:janitor_keep_releases),
      worktrees: st.worktrees || cfg.get(:worktree_root)
    ]

    try do
      %{deleted: d} = sweep(o)
      if d != [], do: Logger.info("janitor removed #{length(d)} entries")
    rescue
      e -> Logger.warning("janitor failed: #{Exception.message(e)}")
    end

    Process.send_after(self(), :sweep, 24 * 3_600_000)
    {:noreply, st}
  end
end
