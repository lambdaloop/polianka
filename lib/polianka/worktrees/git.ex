defmodule Polianka.Worktrees.Git do
  @moduledoc """
  `git` as an OS process under MuonTrap (§13a): every call has a timeout; on timeout or when
  the calling process dies the git process group gets SIGTERM, then SIGKILL after the grace
  (`Polianka.GitLock.grace_ms/0`). Writes hold the per-repo lock (`Polianka.GitLock`), reads
  run with GIT_OPTIONAL_LOCKS=0. Never a bare `System.cmd`.

  Returns `{:ok, stdout}`, `{:error, {:exit, code, output}}` or `{:error, :timeout}`.
  """
  alias Polianka.Persist.Raw

  require Logger

  # Subcommands that may write the index, refs or the work tree. Everything else is a read and
  # runs with GIT_OPTIONAL_LOCKS=0 (so `status` never takes index.lock to refresh stat data).
  @writes ~w(add am apply branch checkout cherry-pick clean commit fetch gc merge mv notes prune
             pull push read-tree rebase reset restore revert rm stash switch symbolic-ref tag
             update-index update-ref worktree)
  @ro_worktree ~w(list)

  # Process-group aware runner: git runs in its own session/group (setsid); SIGTERM from
  # MuonTrap (timeout, or the calling process died) is forwarded to the whole group, which
  # gets SIGKILL only after the grace. Git removes its index.lock on SIGTERM.
  @wrapper ~S"""
  setsid "$0" "$@" &
  p=$!
  # gone PID: exited (a zombie counts as exited). One grace sleep per wrapper, not a poll
  # (a poll forked one sleep per 0.1 s in every wrapper at once).
  gone() { read -r s 2>/dev/null </proc/$1/stat || return 0; case $s in *") Z "*|*") X "*) return 0;; esac; return 1; }
  trap 'kill -TERM -$p 2>/dev/null; gone $p || sleep "$PK_GIT_GRACE_SECS"; kill -KILL -$p 2>/dev/null; exit 143' TERM INT HUP
  wait $p
  """

  @doc """
  Run `git -C dir args...`. Options: `timeout` (ms), `env` (list of {k, v}), `ok_codes`,
  `lock` (default: true for writes; false skips the per-repo write lock), `lock_timeout`.
  """
  def run(dir, args, opts \\ []) do
    ok_codes = Keyword.get(opts, :ok_codes, [0])
    timeout = Keyword.get(opts, :timeout, Polianka.Config.get(:git_default_ms))
    t0 = System.monotonic_time(:millisecond)
    r = exec(dir, args, opts)
    ms = System.monotonic_time(:millisecond) - t0

    status =
      case r do
        {:ok, _, c} -> c
        {:error, e} -> e
      end

    :telemetry.execute([:polianka, :git], %{ms: ms}, %{cmd: hd(args), status: status})

    case r do
      {:error, :timeout} ->
        Logger.warning("git #{Enum.join(args, " ")} in #{dir} timed out after #{timeout} ms")
        {:error, :timeout}

      {:error, :lock_timeout} ->
        {:error, :lock_timeout}

      {:ok, out, c} ->
        if c in ok_codes, do: {:ok, out}, else: {:error, {:exit, c, out}}
    end
  end

  @doc "main, master, then the branch HEAD points at (\"main\" when none exists yet)."
  def default_branch(repo) do
    Enum.find(["main", "master"], &match?({:ok, _}, rev(repo, "refs/heads/" <> &1, timeout: 10_000))) ||
      head_branch(repo) || "main"
  end

  defp head_branch(repo) do
    case run(repo, ["symbolic-ref", "-q", "--short", "HEAD"], timeout: 10_000) do
      {:ok, out} when out != "" -> String.trim(out)
      _ -> nil
    end
  end

  @doc """
  The owner line of a tree: `polianka-owner` in its admin folder (`<repo>/.git/worktrees/<name>`), naming the
  session that made it and its topic. Written at create; it goes away with the tree.
  """
  def write_owner(tree, session_id, topic, extra \\ %{}) do
    with {:ok, gd} <- run(tree, ["rev-parse", "--absolute-git-dir"], timeout: 10_000) do
      lines =
        ["session #{session_id}", "topic #{topic}"] ++
          Enum.flat_map(["purpose", "created"], fn k ->
            case Map.get(extra, k) do
              v when is_binary(v) and v != "" -> ["#{k} #{String.replace(v, "\n", " ")}"]
              _ -> []
            end
          end)

      body = Enum.join(lines, "\n") <> "\n"
      gd = String.trim(gd)
      # the copy in the common git dir is the one the hub trusts: a session may write its tree's admin folder
      # (and others' in the same repo) but not `<repo>/.git` itself, so it cannot claim a tree it did not make
      _ = File.mkdir_p(Path.dirname(record_path(gd)))
      _ = backfill_owners(gd)
      _ = Raw.write(:marker, record_path(gd), body)
      Raw.write(:marker, Path.join(gd, "polianka-owner"), body)
    end
  end

  @doc """
  Where the hub keeps its own copy of a tree's owner line: `<repo>/.git/polianka-owners/<admin folder name>`.
  The admin folder is `<repo>/.git/worktrees/<name>`, which sessions can write; this folder they cannot.
  """
  def record_path(admin), do: Path.join([Path.dirname(Path.dirname(admin)), "polianka-owners", Path.basename(admin)])

  @doc """
  The owner text of an admin folder: the hub's own copy, nothing else. Trees made before copies existed
  are copied once (the first read in a repo with no `.backfilled` marker copies every admin folder's owner
  file, then writes the marker); after that an admin folder without a copy has no owner, so a session
  cannot make a fresh admin folder and claim a tree.
  """
  def owner_text(admin) do
    case File.read(record_path(admin)) do
      {:ok, body} ->
        {:ok, body}

      _ ->
        if backfill_owners(admin), do: File.read(record_path(admin)), else: {:error, :enoent}
    end
  end

  # copies the owner file of every existing admin folder next to the hub's records, once per repo;
  # true when this call did it
  defp backfill_owners(admin) do
    dir = Path.dirname(record_path(admin))
    marker = Path.join(dir, ".backfilled")

    if File.exists?(marker) do
      false
    else
      _ = File.mkdir_p(dir)
      wt = Path.dirname(admin)

      for name <- List.wrap(File.ls(wt) |> elem(1)),
          not File.exists?(Path.join(dir, name)),
          {:ok, body} <- [File.read(Path.join([wt, name, "polianka-owner"]))] do
        Raw.write(:marker, Path.join(dir, name), body)
      end

      Raw.write(:marker, marker, "")
      true
    end
  end

  @doc "The session id on a tree's owner line, or nil when the tree has none."
  def owner(tree) do
    case owner_info(tree) do
      %{"session" => sid} -> sid
      _ -> nil
    end
  end

  @doc "The owner line parsed into `%{\"session\", \"topic\", \"purpose\", \"created\"}` (keys present when written), or nil."
  def owner_info(tree) do
    with {:ok, gd} <- run(tree, ["rev-parse", "--absolute-git-dir"], timeout: 10_000),
         {:ok, body} <- owner_text(String.trim(gd)) do
      case parse_owner(body) do
        m when map_size(m) == 0 -> nil
        m -> m
      end
    else
      _ -> nil
    end
  end

  @doc "Parse the text of a `polianka-owner` file into `%{\"session\", \"topic\", \"purpose\", \"created\"}` (empty map when none)."
  def parse_owner(body) do
    body
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, " ", parts: 2) do
        [k, v] when k in ["session", "topic", "purpose", "created"] -> Map.put(acc, k, v)
        _ -> acc
      end
    end)
  end

  @doc "Parse `git worktree list --porcelain` output into `%{path, head, branch, prunable}` maps (branch is the short name, nil when detached)."
  def parse_worktrees(out) do
    out
    |> String.split("\n\n", trim: true)
    |> Enum.map(fn block ->
      Enum.reduce(String.split(block, "\n", trim: true), %{path: nil, head: nil, branch: nil, prunable: false}, fn line,
                                                                                                                   acc ->
        cond do
          String.starts_with?(line, "worktree ") ->
            %{acc | path: String.replace_prefix(line, "worktree ", "")}

          String.starts_with?(line, "HEAD ") ->
            %{acc | head: String.replace_prefix(line, "HEAD ", "")}

          String.starts_with?(line, "branch refs/heads/") ->
            %{acc | branch: String.replace_prefix(line, "branch refs/heads/", "")}

          String.starts_with?(line, "prunable") ->
            %{acc | prunable: true}

          true ->
            acc
        end
      end)
    end)
    |> Enum.reject(&is_nil(&1.path))
  end

  @doc "True for a subcommand that only reads (gets GIT_OPTIONAL_LOCKS=0 and no write lock)."
  def read_only?(args) do
    case skip_globals(args) do
      ["worktree", sub | _] ->
        sub in @ro_worktree

      ["branch" | rest] ->
        rest == [] or
          Enum.all?(
            rest,
            &(&1 in ~w(--list -l -a -r -v -vv --show-current) or String.starts_with?(&1, "--format=") or
                String.starts_with?(&1, "--sort="))
          )

      [sub | _] ->
        sub not in @writes

      [] ->
        true
    end
  end

  defp skip_globals(["-c", _ | rest]), do: skip_globals(rest)
  defp skip_globals(["-C", _ | rest]), do: skip_globals(rest)
  defp skip_globals(["--no-pager" | rest]), do: skip_globals(rest)
  defp skip_globals(args), do: args

  @doc "The environment a git call gets (exposed for tests)."
  def env_for(args, extra \\ []) do
    base = [
      {"GIT_TERMINAL_PROMPT", "0"},
      {"LC_ALL", "C"},
      {"PK_GIT_GRACE_SECS", :erlang.float_to_binary(max(Polianka.GitLock.grace_ms(), 100) / 1000, decimals: 3)}
    ]

    ro = if read_only?(args), do: [{"GIT_OPTIONAL_LOCKS", "0"}], else: []
    base ++ ro ++ extra
  end

  # {:ok, out, code} | {:error, :timeout | :lock_timeout}
  defp exec(dir, args, opts) do
    write? = not read_only?(args)

    if write? and Keyword.get(opts, :lock, true) do
      Polianka.GitLock.with_lock(dir, fn -> exec_retry(dir, args, opts) end, Keyword.get(opts, :lock_timeout, 60_000))
    else
      if write?, do: exec_retry(dir, args, opts), else: exec1(dir, args, opts)
    end
  end

  # A write that hit an existing index.lock: clear it if provably stale, retry once.
  # A write that timed out (its group got TERM, then KILL): leave the checkout consistent.
  defp exec_retry(dir, args, opts) do
    case exec1(dir, args, opts) do
      {:error, :timeout} = r ->
        Polianka.GitLock.recover(dir)
        r

      {:ok, out, c} = r when c != 0 ->
        if String.contains?(out, "index.lock") and String.contains?(out, "File exists") and
             Polianka.GitLock.clear_stale(dir) == :cleared,
           do: exec1(dir, args, opts),
           else: r

      r ->
        r
    end
  end

  # MuonTrap.cmd acknowledges every chunk of output to its port (flow control). When git finishes just
  # after its last chunk the port's stdin is already gone, the ack write fails with :epipe and the port
  # sends that as an exit signal that kills the caller, although git itself was fine (first run on a fresh
  # node, NFS: 168 a day). exec_port no longer acks small outputs (see there). What remains of such a death
  # is caught here: each call runs in a monitored child process, and a call that only reads is retried once
  # when it died quickly. A write may already have finished when its runner died: no retry for it.
  defp exec1(dir, args, opts), do: exec_isolated(fn -> exec_port(dir, args, opts) end, opts, attempts(args))

  # A spawn that moved a spare into place: create its branch, point HEAD at it (and reset when asked).
  # A later failure takes the branch back so a retry can reuse the name instead of hitting "already exists".
  @doc false
  def finish_moved(repo, req, to) do
    ms = Polianka.Config.get(:repo_admin_ms)

    with {:ok, _} <- run(repo, ["branch", req.branch, req.commit], timeout: ms) do
      with {:ok, _} <- run(req.dest, ["symbolic-ref", "HEAD", "refs/heads/" <> req.branch], timeout: ms),
           {:ok, _} <-
             if(req[:reset], do: run(req.dest, ["reset", "-q", "--hard", req.commit], timeout: to), else: {:ok, ""}) do
        :ok
      else
        err ->
          drop_branch(repo, req.branch)
          err
      end
    end
  end

  @doc false
  def drop_branch(_repo, nil), do: :ok

  def drop_branch(repo, branch),
    do: run(repo, ["update-ref", "-d", "refs/heads/" <> branch], timeout: Polianka.Config.get(:repo_admin_ms))

  # A read that died (a stray :epipe under load) is run again up to three times in all. Writes run once: a write may
  # already have happened.
  @doc false
  def attempts(args), do: if(read_only?(args), do: 3, else: 1)

  # a runner that died within this long took the :epipe path (the ack right after git's last output), not a
  # git that hung or was killed: a second try is cheap. A later death is not retried (it doubled a slow call).
  defp quick_death_ms, do: Polianka.Config.get(:git_quick_death_ms)

  @doc false
  def exec_isolated(fun, opts, tries) do
    started = System.monotonic_time(:millisecond)
    limit = Keyword.get(opts, :timeout, Polianka.Config.get(:git_default_ms)) + Polianka.GitLock.grace_ms() + 10_000
    caller = self()

    {pid, ref} =
      spawn_monitor(fn ->
        me = self()
        # the git process group must still go when the caller dies (MuonTrap closes on our exit)
        spawn(fn ->
          cref = Process.monitor(caller)
          wref = Process.monitor(me)

          receive do
            {:DOWN, ^cref, :process, _, why} -> Process.exit(me, if(why == :normal, do: :kill, else: why))
            {:DOWN, ^wref, :process, _, _} -> :ok
          end
        end)

        exit({:git_result, fun.()})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:git_result, r}} ->
        r

      {:DOWN, ^ref, :process, ^pid, why} ->
        died(why, System.monotonic_time(:millisecond) - started, fun, opts, tries)
    after
      limit ->
        Process.exit(pid, :kill)
        {:error, :timeout}
    end
  end

  defp died(why, elapsed, fun, opts, tries) do
    died = inspect(why)

    if tries > 1 and elapsed < quick_death_ms() do
      Logger.warning("git call died (#{died}) after #{elapsed} ms, retrying once")
      exec_isolated(fun, opts, tries - 1)
    else
      Logger.warning("git call died (#{died}) after #{elapsed} ms, not retried (tries left #{tries - 1})")
      {:ok, "git call died: #{died}", 127}
    end
  end

  # MuonTrap's flow control: the port process stops reading git's output once `@stdio_window` bytes are
  # unacknowledged. MuonTrap.cmd acks every chunk, and that write races the end of the muontrap process
  # (:epipe, see exec1). A window this big is never reached by git's output of the calls here, and acks go
  # out only when half of it is in, so a normal call writes to the port only to close it.
  @stdio_window 1_073_741_824

  defp exec_port(dir, args, opts) do
    timeout = Keyword.get(opts, :timeout, Polianka.Config.get(:git_default_ms))
    env = env_for(args, Keyword.get(opts, :env, []))
    grace = Polianka.GitLock.grace_ms()
    stderr? = Keyword.get(opts, :stderr, true)

    try do
      case muontrap_cmd("sh", ["-c", @wrapper, git(), "-C", dir | args],
             timeout: timeout,
             stderr_to_stdout: stderr?,
             env: env,
             delay_to_sigkill: grace + 2_000,
             stdio_window: @stdio_window
           ) do
        {_out, :timeout} -> {:error, :timeout}
        {out, c} -> {:ok, out, c}
      end
    rescue
      e -> {:ok, Exception.message(e), 127}
    end
  end

  # What MuonTrap.cmd does (same options, same timeout and kill behaviour), except that output is acked
  # in batches of half the window instead of per chunk.
  defp muontrap_cmd(cmd, args, opts) do
    options = MuonTrap.Options.validate(:cmd, cmd, args, opts)
    timer_msg = {:timeout, make_ref()}
    timer = Process.send_after(self(), timer_msg, Keyword.fetch!(opts, :timeout))

    try do
      port =
        Port.open(
          {:spawn_executable, to_charlist(MuonTrap.Port.muontrap_path())},
          MuonTrap.Port.port_options(options, ["--capture-output"])
        )

      collect(port, [], 0, timer_msg)
    after
      if Process.cancel_timer(timer) == false do
        receive do
          ^timer_msg -> :ok
        after
          0 -> :ok
        end
      end
    end
  end

  defp collect(port, acc, unacked, timer_msg) do
    receive do
      {^port, {:data, data}} ->
        unacked = unacked + byte_size(data)

        if unacked >= div(@stdio_window, 2) do
          MuonTrap.Port.report_bytes_handled(port, unacked)
          collect(port, [data | acc], 0, timer_msg)
        else
          collect(port, [data | acc], unacked, timer_msg)
        end

      {^port, {:exit_status, status}} ->
        {output(acc), status}

      ^timer_msg ->
        Port.close(port)
        {output(acc), :timeout}
    end
  end

  defp output(acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  @doc "`git rev-parse` to a sha (trimmed)."
  def rev(dir, ref, opts \\ []) do
    case run(dir, ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"], opts) do
      {:ok, out} -> {:ok, String.trim(out)}
      e -> e
    end
  end

  @doc "True/false for an exit-code-only command (0 = true, 1 = false)."
  def test(dir, args, opts \\ []) do
    case code(dir, args, opts) do
      {:ok, 0, _} -> {:ok, true}
      {:ok, 1, _} -> {:ok, false}
      {:ok, c, out} -> {:error, {:exit, c, out}}
      e -> e
    end
  end

  @doc "Run and return `{:ok, exit_code, output}` (any code) or `{:error, :timeout | :lock_timeout}`."
  def code(dir, args, opts \\ []) do
    case exec(dir, args, opts) do
      {:ok, out, c} -> {:ok, c, out}
      e -> e
    end
  end

  @doc """
  Run `fun` while holding the per-repo git lock (one writer per checkout at a time). Callers that
  mutate a checkout (checkout, apply, worktree add) wrap their calls in this so two long-lived
  processes never race on `.git/index.lock`. `timeout` bounds the wait for the lock.
  """
  def serial(dir, fun, timeout \\ 60_000) do
    Polianka.GitLock.with_lock(dir, fun, timeout)
  end

  defp git, do: System.get_env("PE_GIT_BIN") || System.find_executable("git") || "git"
end
