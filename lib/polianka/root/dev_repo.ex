defmodule Polianka.Root.DevRepo do
  @moduledoc """
  dev/ as its own git repo (TS ledger/devrepo.ts, R43): init, managed .gitignore block, size cap, debounced
  auto-commit, `dev.committed`.

  `touch(repo, reason, node, on_commit)` marks dev/ dirty (turn end etc.); one debouncer process per repo commits
  after `debounce_ms` (at most `max_delay_ms` after the first mark) and calls `on_commit.(result)` with
  `%{"sha", "files", "bytes", "excluded", "reason", "message", "nodes"}`. `commit_now/3` is the synchronous path.
  """
  alias Polianka.Persist.Raw

  use GenServer
  require Logger

  @vsn 3

  defmodule State do
    @moduledoc false
    @enforce_keys [:repo, :debounce, :max_delay]
    # fails/blocked_until/reported: the index.lock backoff (a held lock is waited out, never removed here)
    defstruct [
      :repo,
      :debounce,
      :max_delay,
      :pending,
      :timer,
      :blocked_until,
      :reported,
      fails: 0,
      lock_backoff: 30_000,
      vsn: 3
    ]
  end

  @start "# >>> polianka managed (edit settings.dev_git.* instead) >>>"
  @stop "# <<< polianka managed <<<"
  @managed [
             "# media & binary data (kept on disk, referenced by path from results/ and posts)"
             | ~w(*.mp4 *.mov *.avi *.mkv *.webm *.gif *.png *.jpg *.jpeg *.tif *.tiff *.bmp *.webp *.svgz *.npy *.npz *.h5 *.hdf5 *.zarr/ *.pt *.pth *.ckpt *.safetensors *.onnx *.parquet *.feather *.arrow *.pkl *.pickle *.mat *.nwb *.slp *.db *.sqlite *.zip *.tar *.tar.gz *.tgz *.7z __pycache__/ .ipynb_checkpoints/ .pixi/ .venv/ node_modules/ wandb/ lightning_logs/ mlruns/ outputs/**/checkpoints/ .polianka/ worktrees/ scratch/ treevee/*/.treevee/cache/)
           ] ++
             [
               "# live-written files: rewritten while `git add` hashes them, never history"
               | ~w(*.log *.log.[0-9]* *.pid *.lock *-wal *-shm *.db-wal *.db-shm *.db-journal hub-data/ .pi/)
             ]
  @max_file 5 * 1024 * 1024

  defp git(dir, args) do
    System.cmd("git", ["-C", dir | args], stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])
  rescue
    e -> {Exception.message(e), 1}
  end

  @doc "Init dev/ as a repo (idempotent). Returns a note when the outer repo did not ignore dev/, else nil."
  def init_repo(repo, host \\ "host") do
    dev = Path.join(repo, "dev")
    File.mkdir_p!(dev)

    note =
      if File.exists?(Path.join(repo, ".git")) and elem(git(repo, ["check-ignore", "-q", "dev/"]), 1) != 0 do
        {gd, 0} = git(repo, ["rev-parse", "--absolute-git-dir"])
        ex = Path.join([String.trim(gd), "info", "exclude"])
        File.mkdir_p!(Path.dirname(ex))
        Raw.append!(:workfile, ex, "\n# polianka: the dev/ repo\n/dev/\n")
        "dev/ was not ignored by the outer repo; added it to .git/info/exclude (consider adding dev/ to .gitignore)"
      end

    write_gitignore(dev)

    unless File.exists?(Path.join(dev, ".git")) do
      git(dev, ["init", "-q", "-b", "main"])
      Raw.write!(:workfile, Path.join(dev, ".gitattributes"), "*.jsonl merge=union\n")

      for {k, v} <- [
            {"user.name", "polianka"},
            {"user.email", "polianka@#{host}.local"},
            {"commit.gpgsign", "false"},
            {"gc.auto", "0"}
          ],
          do: git(dev, ["config", k, v])

      size_cap(dev)
      git(dev, ["add", "-A"])
      git(dev, ["commit", "-q", "--no-verify", "--allow-empty", "-m", "polianka: init dev repo"])
    end

    note
  end

  defp write_gitignore(dev) do
    f = Path.join(dev, ".gitignore")
    block = Enum.join([@start | @managed] ++ [@stop], "\n")

    cur =
      case File.read(f) do
        {:ok, b} -> b
        _ -> ""
      end

    next =
      case {:binary.match(cur, @start), :binary.match(cur, @stop)} do
        {{i, _}, {j, l}} when j > i ->
          binary_part(cur, 0, i) <> block <> binary_part(cur, j + l, byte_size(cur) - j - l)

        _ ->
          if(cur == "", do: "", else: String.trim_trailing(cur, "\n") <> "\n") <> block <> "\n"
      end

    if next != cur, do: Raw.write!(:workfile, f, next)
  end

  defp size_cap(dev) do
    {st, _} = git(dev, ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
    ex = Path.join([dev, ".git", "info", "exclude"])

    for rec <- String.split(st, "\0"),
        byte_size(rec) >= 4,
        rel = binary_part(rec, 3, byte_size(rec) - 3),
        not String.starts_with?(rel, ["worktrees/", "scratch/"]),
        {:ok, %{type: :regular, size: n}} <- [File.stat(Path.join(dev, rel))],
        n > @max_file do
      File.mkdir_p!(Path.dirname(ex))
      Raw.append!(:workfile, ex, "# polianka size-cap\n/#{rel}\n")
      git(dev, ["rm", "-q", "--cached", "--", rel])
      %{"path" => rel, "bytes" => n}
    end
  end

  @doc "Commit dev/ now. `{:ok, result}`, `:clean` (nothing to commit) or `{:error, why}`."
  def commit_now(repo, reason, nodes \\ []) do
    dev = Path.join(repo, "dev")
    if not File.exists?(Path.join(dev, ".git")), do: init_repo(repo)
    excluded = size_cap(dev)
    {add_out, add_rc} = git(dev, ["add", "-A"])

    case git(dev, ["diff", "--cached", "--numstat"]) do
      {"", 0} when add_rc != 0 ->
        {:error, {:add, String.trim(add_out)}}

      {"", 0} ->
        :clean

      {num, 0} ->
        # stderr is merged into the output: keep the numstat rows, not git's warning lines among them
        case numstat_rows(num) do
          [] -> if add_rc != 0, do: {:error, {:add, String.trim(add_out)}}, else: :clean
          rows -> commit_staged(dev, rows, reason, nodes, excluded)
        end

      {out, _} ->
        {:error, String.slice(String.trim(out), 0, 300)}
    end
  end

  @doc false
  # `git diff --numstat` rows are `added<TAB>deleted<TAB>path` (`-` for binary); anything else is a git warning
  def numstat_rows(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.map(&String.split(&1, "\t", parts: 3))
    |> Enum.filter(fn
      [a, d, _path] -> a =~ ~r/^(\d+|-)$/ and d =~ ~r/^(\d+|-)$/
      _ -> false
    end)
  end

  defp commit_staged(dev, rows, reason, nodes, excluded) do
    bytes =
      Enum.reduce(rows, 0, fn [_, _, p | _], acc ->
        acc +
          case File.stat(Path.join(dev, p)) do
            {:ok, s} -> s.size
            _ -> 0
          end
      end)

    msg = "polianka: #{reason}" <> if(nodes != [], do: " (#{Enum.join(nodes, ", ")})", else: "")

    case git(dev, ["commit", "-q", "--no-verify", "-m", msg]) do
      {_, 0} ->
        {sha, _} = git(dev, ["rev-parse", "HEAD"])

        {:ok,
         %{
           "sha" => String.trim(sha),
           "files" => length(rows),
           "bytes" => bytes,
           "excluded" => excluded,
           "reason" => reason,
           "message" => msg,
           "nodes" => nodes
         }}

      {out, _} ->
        {:error, String.slice(String.trim(out), 0, 300)}
    end
  end

  # ---------------------------------------------------------------- debouncer

  @doc "Mark dev/ dirty: a debounced commit follows. Starts the repo's debouncer on first use."
  def touch(repo, reason, node, on_commit, opts \\ []) do
    name = {:global, {__MODULE__, Path.expand(repo)}}

    pid =
      case GenServer.whereis(name) do
        nil ->
          case GenServer.start(__MODULE__, {repo, opts}, name: name) do
            {:ok, p} -> p
            {:error, {:already_started, p}} -> p
          end

        p ->
          p
      end

    GenServer.cast(pid, {:touch, reason, node, on_commit})
    pid
  end

  @doc "Commit any pending touch now (tests, shutdown)."
  def flush(pid), do: GenServer.call(pid, :flush, 60_000)

  @impl true
  def init({repo, opts}) do
    {:ok,
     %State{
       repo: repo,
       lock_backoff: opts[:lock_backoff_ms] || 30_000,
       debounce: opts[:debounce_ms] || String.to_integer(System.get_env("POLIANKA_DEV_COMMIT_DEBOUNCE_MS", "20000")),
       max_delay: opts[:max_delay_ms] || 300_000
     }}
  end

  @impl true
  def handle_cast({:touch, reason, node, cb}, st) do
    now = System.monotonic_time(:millisecond)
    p = st.pending || %{reason: reason, nodes: [], first: now, cb: cb}
    p = %{p | cb: cb, nodes: if(node && node not in p.nodes, do: p.nodes ++ [node], else: p.nodes)}
    if st.timer, do: Process.cancel_timer(st.timer)
    wait = max(0, min(st.debounce, p.first + st.max_delay - now))
    wait = if st.blocked_until, do: max(wait, st.blocked_until - now), else: wait
    {:noreply, %{st | pending: p, timer: Process.send_after(self(), :flush, wait)}}
  end

  @impl true
  def handle_info(:flush, st), do: {:noreply, do_flush(st) |> elem(1)}

  @impl true
  def handle_call(:flush, _from, st) do
    {r, st} = do_flush(st)
    {:reply, r, st}
  end

  defp safe_commit(repo, p) do
    commit_now(repo, p.reason, p.nodes)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp do_flush(%{pending: nil} = st), do: {nil, st}

  defp do_flush(%{pending: p} = st) do
    if st.timer, do: Process.cancel_timer(st.timer)
    dev = Path.join(st.repo, "dev")

    r =
      cond do
        not File.dir?(dev) -> :gone
        lock_present?(dev) -> {:error, :index_locked}
        true -> safe_commit(st.repo, p)
      end

    case r do
      {:ok, res} ->
        run_cb(p.cb, res)
        {r, st |> unblocked() |> Map.merge(%{pending: nil, timer: nil})}

      :clean ->
        {r, st |> unblocked() |> Map.merge(%{pending: nil, timer: nil})}

      {:error, why} = e ->
        if why == :index_locked or inspect(why) =~ "index.lock",
          do: lock_blocked(st, p, e, dev),
          else: retry_or_drop(st, p, e)

      dropped ->
        Logger.warning("dev repo commit for #{st.repo} gave no callback: #{inspect(dropped)}")
        {r, %{st | pending: nil, timer: nil}}
    end
  end

  # the callback waits up to max_delay in the state: a fun would break (badfun) after two reloads of its module, so
  # {m, f, a} is accepted too and called with the result appended
  defp run_cb(nil, _res), do: nil
  defp run_cb(f, res) when is_function(f, 1), do: f.(res)
  defp run_cb({m, f, a}, res), do: apply(m, f, a ++ [res])

  # ---------------------------------------------------------------- index.lock backoff
  #
  # A held or leftover dev/.git/index.lock fails every `git add`. Retrying on the debounce interval and then
  # dropping the pending commit (the old behaviour) logged a failure per attempt and lost the commit until the
  # next turn end. Now the commit stays pending and the repo backs off (doubling, capped), one log line per lock
  # state change. The lock itself is never removed here: it may belong to a live git of the user.

  @max_backoff 30 * 60_000

  defp lock_present?(dev) do
    case Polianka.GitLock.index_lock(dev) do
      nil -> false
      lock -> File.exists?(lock)
    end
  end

  defp lock_blocked(st, p, e, dev) do
    if st.timer, do: Process.cancel_timer(st.timer)
    fails = st.fails + 1
    delay = min(st.lock_backoff * Integer.pow(2, min(fails - 1, 20)), max(@max_backoff, st.lock_backoff))
    state = lock_state(dev)
    log_lock(st, state, fails, delay)

    {e,
     %{
       st
       | fails: fails,
         reported: state,
         blocked_until: System.monotonic_time(:millisecond) + delay,
         timer: Process.send_after(self(), :flush, delay),
         pending: Map.delete(p, :tries)
     }}
  end

  defp lock_state(dev) do
    lock = Polianka.GitLock.index_lock(dev)

    case lock && File.stat(lock, time: :posix) do
      {:ok, s} ->
        age = System.os_time(:second) - s.mtime

        kind =
          if Polianka.GitLock.held?(lock, dev),
            do: :held,
            else: if(age >= Polianka.GitLock.stale_s(), do: :stale, else: :fresh)

        {kind, lock, age}

      _ ->
        {:unknown, lock, 0}
    end
  end

  defp log_lock(st, {kind, lock, age}, fails, delay) do
    msg =
      "dev repo commit for #{st.repo} is waiting on #{lock} (#{kind}, #{age}s old, attempt #{fails}); " <>
        "retry in #{delay} ms, the lock is not removed automatically"

    if match?({^kind, _, _}, st.reported), do: Logger.debug(msg), else: Logger.warning(msg)
  end

  defp unblocked(%{fails: 0} = st), do: st

  defp unblocked(st) do
    Logger.info("dev repo commit for #{st.repo} is no longer blocked by index.lock after #{st.fails} attempts")
    %{st | fails: 0, blocked_until: nil, reported: nil}
  end

  @max_tries 3

  # a git error (index lock, busy disk) must not lose the pending commit: try again a few times
  defp retry_or_drop(st, p, {:error, _} = e) do
    tries = Map.get(p, :tries, 0) + 1

    if tries < @max_tries do
      Logger.warning("dev repo commit for #{st.repo} failed (#{inspect(e)}), retrying")
      timer = Process.send_after(self(), :flush, max(st.debounce, 50))
      {e, %{st | pending: Map.put(p, :tries, tries), timer: timer}}
    else
      Logger.warning("dev repo commit for #{st.repo} gave no callback: #{inspect(e)}")
      {e, %{st | pending: nil, timer: nil}}
    end
  end

  @impl true
  def code_change(_old, %{} = st, _extra),
    do: {:ok, struct(State, st |> Map.delete(:__struct__) |> Map.put(:vsn, @vsn))}
end
