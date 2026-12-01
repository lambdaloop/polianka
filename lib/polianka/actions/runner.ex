defmodule Polianka.Actions.Runner do
  @moduledoc """
  Action runner (D71), port of `ext/src/actions/runner.ts`: previous → run → health
  (retries) → rollback → health. Deterministic, no LLM. Commands run under MuonTrap (§13a):
  no shell, a timeout per step, the whole process group killed on timeout. The exec function
  is injectable (`deps.exec`) so tests need no real processes.

  `exec.(argv, %{cwd, timeout_ms, env, on_output})` returns
  `%{code: int | nil, signal: nil, stdout: binary, timed_out: bool, error: binary | nil}`.
  """
  alias Polianka.Actions.Decl
  alias Polianka.Persist.Raw
  require Logger

  @max_capture 64 * 1024

  # ------------------------------------------------------------------ exec

  defmodule Sink do
    @moduledoc false
    defstruct [:fun]

    @type t :: %__MODULE__{fun: (term() -> term()) | nil}

    defimpl Collectable do
      def into(%{fun: f} = s) do
        {s,
         fn
           acc, {:cont, chunk} ->
             f.(IO.iodata_to_binary(chunk))
             acc

           acc, :done ->
             acc

           _, :halt ->
             :ok
         end}
      end
    end
  end

  # The command runs in its own session (setsid), so it and everything it spawns share one
  # process group. MuonTrap only signals its direct child (this wrapper), so the wrapper turns
  # MuonTrap's SIGTERM into TERM to the whole group, then KILL after 3 s (TS: detached + kill -pgid).
  @wrapper ~S"""
  errf=$1; shift
  dr=
  # gone PID: the process has exited. A zombie counts as exited (its parent reaps it with wait).
  gone() { read -r s 2>/dev/null </proc/$1/stat || return 0; case $s in *") Z "*|*") X "*) return 0;; esac; return 1; }
  if [ -n "$errf" ]; then
    # stderr goes through a fifo: the first 1 MB is kept, the rest is drained and dropped.
    # stdout goes to a file, not the pipe: MuonTrap acks every piped chunk, and that ack can
    # race the exit of a fast command (write to a closed pipe, port exits :epipe, caller dies).
    mkfifo "$errf.p" || exit 127
    # the drain has a session of its own, so its head and cat can be killed together
    setsid sh -c 'head -c 1048576 >"$1"; cat >/dev/null' drain "$errf" <"$errf.p" &
    dr=$!
    setsid "$@" >"$errf.out" 2>"$errf.p" &
  else
    setsid "$@" &
  fi
  pid=$!
  stop() {
    kill -TERM -$pid 2>/dev/null
    # one grace period for the group: a single sleep, not a poll per process (a leader that
    # has already exited needs none)
    gone $pid || { sleep 0.1; gone $pid || sleep 3; }
    kill -KILL -$pid 2>/dev/null
    [ -n "$dr" ] && kill -KILL -$dr 2>/dev/null
    rm -f "$errf.p"
    exit 143
  }
  trap stop TERM INT HUP
  wait $pid
  rc=$?
  # the command is done: what it left in its group goes too, and so does whatever still holds its stderr
  kill -KILL -$pid 2>/dev/null
  if [ -n "$dr" ]; then
    gone $dr || { sleep 0.1; gone $dr || sleep 2; }
    kill -KILL -$dr 2>/dev/null
    wait $dr
  fi
  [ -n "$errf" ] && rm -f "$errf.p"
  exit $rc
  """

  @doc """
  Real exec: MuonTrap, stdout captured (≤ 64 KB) or streamed to `on_output` (stderr merged in).
  In capture mode stderr comes back separately as `stderr` (the runner logs it). A relative
  command (`./x`, `bin/x`) resolves against `cwd` only; a bare name searches the PATH of the
  env given to the runner. On timeout the whole process group is killed.
  """
  def default_exec([cmd | args], o) do
    cap = o[:on_output] == nil

    case resolve(cmd, o.cwd, o[:env]) do
      nil ->
        %{code: nil, signal: nil, stdout: "", timed_out: false, error: "spawn #{cmd} ENOENT"}

      exe ->
        errf = if cap, do: Path.join(System.tmp_dir!(), "pol-act-err-#{System.unique_integer([:positive])}"), else: ""
        into = if cap, do: "", else: %__MODULE__.Sink{fun: o.on_output}

        opts =
          [cd: o.cwd, timeout: o.timeout_ms, into: into, stderr_to_stdout: not cap, delay_to_sigkill: 6_000] ++
            if(o[:env], do: [env: o.env], else: [])

        try do
          {out, res} = Polianka.PortCmd.cmd("/bin/sh", ["-c", @wrapper, "pol-action", errf, exe | args], opts)
          err = if cap, do: read_err(errf), else: ""
          stdout = if cap, do: read_err(errf <> ".out"), else: out

          case res do
            :timeout ->
              %{code: nil, signal: "SIGTERM", stdout: capture(stdout, cap), stderr: err, timed_out: true, error: nil}

            code ->
              %{code: code, signal: nil, stdout: capture(stdout, cap), stderr: err, timed_out: false, error: nil}
          end
        rescue
          e -> %{code: nil, signal: nil, stdout: "", timed_out: false, error: Exception.message(e)}
        after
          if errf != "",
            do:
              (
                File.rm(errf)
                File.rm(errf <> ".p")
                File.rm(errf <> ".out")
              )
        end
    end
  end

  defp read_err(f) do
    case File.read(f) do
      {:ok, b} -> binary_part(b, 0, min(byte_size(b), @max_capture))
      _ -> ""
    end
  end

  @doc "Resolve a command: with a `/` against `cwd` only, else on the env's PATH (falling back to ours)."
  def resolve(cmd, cwd, env) do
    if String.contains?(cmd, "/") do
      p = Path.expand(cmd, cwd)
      if File.regular?(p), do: p
    else
      path =
        Enum.find_value(env || [], fn {k, v} -> if to_string(k) == "PATH", do: to_string(v) end) ||
          System.get_env("PATH", "")

      path
      |> String.split(":", trim: true)
      |> Enum.map(&Path.join(Path.expand(&1, cwd), cmd))
      |> Enum.find(&(File.regular?(&1) and executable?(&1)))
    end
  end

  defp executable?(p) do
    case File.stat(p) do
      {:ok, %{mode: m}} -> Bitwise.band(m, 0o111) != 0
      _ -> false
    end
  end

  defp capture(out, true) when is_binary(out), do: binary_part(out, 0, min(byte_size(out), @max_capture))
  defp capture(_, _), do: ""

  @doc "XDG_RUNTIME_DIR / DBUS for `systemctl --user` when there is no login session."
  def runner_env(base \\ System.get_env(), uid \\ uid(), exists \\ &File.exists?/1) do
    env = Map.put(base, "PATH", merge_path(base["PATH"], login_path()))

    env =
      if !env["XDG_RUNTIME_DIR"] and exists.("/run/user/#{uid}"),
        do: Map.put(env, "XDG_RUNTIME_DIR", "/run/user/#{uid}"),
        else: env

    if (!env["DBUS_SESSION_BUS_ADDRESS"] and env["XDG_RUNTIME_DIR"]) && exists.("#{env["XDG_RUNTIME_DIR"]}/bus"),
      do: Map.put(env, "DBUS_SESSION_BUS_ADDRESS", "unix:path=#{env["XDG_RUNTIME_DIR"]}/bus"),
      else: env
  end

  @doc """
  PATH entries of the user's login shell (node/npm via nvm, cargo, ~/.local/bin...), added after the
  service's own PATH: actions ran with the user's PATH under the TS hub, and systemd units don't get it.
  Cached; falls back to the newest ~/.nvm node bin and the usual user dirs.
  """
  def login_path do
    case :persistent_term.get({__MODULE__, :login_path}, nil) do
      nil ->
        p = merge_path(shell_path() || "", fallback_path())
        :persistent_term.put({__MODULE__, :login_path}, p)
        p

      p ->
        p
    end
  end

  @doc """
  PATH for the processes the hub launches (jcode daemons and their sessions): the hub's own PATH,
  then the user's login-shell PATH. When the login shell can't be read, the usual user dirs stand
  in. ~/.local/bin and ~/.cargo/bin are added when they exist and are missing. Cached, computed
  once, and logged once (prewarmed at boot so a launch never waits on the login shell).
  """
  def child_path do
    case :persistent_term.get({__MODULE__, :child_path}, nil) do
      nil ->
        p = child_path_for(System.get_env("PATH"), shell_path(), System.user_home!())
        :persistent_term.put({__MODULE__, :child_path}, p)
        Logger.info("hub child PATH: #{p}")
        p

      p ->
        p
    end
  end

  @doc false
  def child_path_for(hub, login, home) do
    base = merge_path(hub, if(login in [nil, ""], do: fallback_path(home), else: login))

    user_dirs =
      ~w(.local/bin .cargo/bin .pixi/bin)
      |> Enum.map(&Path.join(home, &1))
      |> Enum.filter(&File.dir?/1)
      |> Enum.join(":")

    merge_path(base, user_dirs)
  end

  @doc false
  def merge_path(base, extra) do
    parts = String.split(base || "", ":", trim: true)
    add = String.split(extra || "", ":", trim: true) |> Enum.reject(&(&1 in parts))
    Enum.join(Enum.uniq(parts ++ add), ":")
  end

  defp shell_path do
    sh = System.get_env("SHELL") || "/bin/bash"
    sh = if File.exists?(sh), do: sh, else: "/bin/bash"
    out = login_path(sh)

    if is_binary(out) and String.contains?(out, "/"),
      do: String.trim(out) |> String.split("\n") |> List.last(),
      else: nil
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # unlinked child: a login shell that fails to start must not take the caller down with it
  defp login_path(sh) do
    me = self()
    ref = make_ref()

    {pid, mon} =
      spawn_monitor(fn ->
        result =
          try do
            System.cmd(sh, ["-lc", "printf '%s' \"$PATH\""], stderr_to_stdout: false, env: Polianka.SafeEnv.env())
          rescue
            e -> {:error, e}
          end

        send(me, {ref, result})
      end)

    out =
      receive do
        {^ref, {out, 0}} -> out
        {^ref, _} -> nil
        {:DOWN, ^mon, :process, ^pid, _} -> nil
      after
        5_000 ->
          Process.exit(pid, :kill)
          nil
      end

    Process.demonitor(mon, [:flush])

    receive do
      {^ref, _} -> :ok
    after
      0 -> :ok
    end

    out
  end

  @doc false
  def fallback_path(home \\ System.user_home!()) do
    nvm =
      Path.wildcard(Path.join(home, ".nvm/versions/node/*/bin"))
      |> Enum.sort_by(&version_key/1, :desc)
      |> Enum.take(1)

    (nvm ++ Enum.map(~w(.local/bin .cargo/bin bin), &Path.join(home, &1)))
    |> Enum.filter(&File.dir?/1)
    |> Enum.join(":")
  end

  defp version_key(p) do
    p
    |> Path.dirname()
    |> Path.basename()
    |> String.trim_leading("v")
    |> String.split(".")
    |> Enum.map(fn x ->
      case Integer.parse(x) do
        {n, _} -> n
        _ -> 0
      end
    end)
  end

  defp uid do
    case File.stat("/proc/self") do
      {:ok, %{uid: u}} -> u
      _ -> 0
    end
  end

  # ------------------------------------------------------------------ log sink

  @doc "Log sink that stops (with a notice) after a size cap. Returns a line function."
  def log_sink(file, cap \\ 512 * 1024) do
    File.mkdir_p!(Path.dirname(file))
    size = :atomics.new(2, [])
    # slot 1: bytes written, slot 2: capped flag

    w = fn s ->
      if :atomics.get(size, 2) == 0 do
        if :atomics.get(size, 1) + byte_size(s) > cap do
          :atomics.put(size, 2, 1)
          Raw.append!(:log, file, "\n[log truncated]\n")
        else
          Raw.append!(:log, file, s)
          :atomics.add(size, 1, byte_size(s))
        end
      end

      :ok
    end

    fn s -> w.(if String.ends_with?(s, "\n"), do: s, else: s <> "\n") end
  end

  # ------------------------------------------------------------------ run

  defp q(argv),
    do: Enum.map_join(argv, " ", fn a -> if Regex.match?(~r/^[\w@%+=:,.\/-]+$/, a), do: a, else: JSON.encode!(a) end)

  @doc """
  Run one action. `deps`: `exec`, `sleep` (ms), `now` (ms), `log` (line), `cwd`, `env`.
  Returns `%{ok, outcome, failed_at, steps, previous_ref, ms}` (outcome "ok" | "rolled_back"
  | "failed" | "rollback_failed").
  """
  def run(decl, values, d) do
    {:ok, st} = Agent.start_link(fn -> %{steps: [], prev: nil} end)
    c = %{decl: decl, values: values, d: d, st: st, t0: d.now.()}

    if abort_for_previous?(c) do
      result(c, "failed", "previous")
    else
      run = exec(c, "run", Decl.build_argv(decl.run, values), decl.timeout_s * 1000, false)

      failed_at =
        cond do
          not ok?(run) -> "run"
          not health(c, "health", prev_vals(c)) -> "health"
          true -> nil
        end

      finish(c, failed_at)
    end
  end

  defp result(%{st: st, d: d, t0: t0}, outcome, failed_at) do
    s = Agent.get(st, & &1)
    Agent.stop(st)

    %{
      ok: outcome == "ok",
      outcome: outcome,
      failed_at: failed_at,
      steps: Enum.reverse(s.steps),
      previous_ref: s.prev,
      ms: d.now.() - t0
    }
  end

  defp ok?(r), do: r.code == 0 and not r.timed_out and is_nil(r[:error])

  defp log_stderr(d, r) do
    err = if is_binary(r[:stderr]), do: r.stderr, else: ""
    if String.trim(err) != "", do: d.log.(String.trim_trailing(err))
  end

  defp exec(%{d: d, st: st}, step, argv, timeout_ms, capture) do
    s0 = d.now.()
    d.log.("$ [#{step}] #{q(argv)}")
    on = if capture, do: nil, else: fn c -> d.log.(String.replace(c, ~r/\n$/, "")) end
    r = d.exec.(argv, %{cwd: d.cwd, timeout_ms: timeout_ms, env: d[:env], on_output: on})
    log_stderr(d, r)
    note = exec_note(r, timeout_ms)
    ms = d.now.() - s0

    rec =
      %{step: step, argv: argv, code: r.code, ok: ok?(r), ms: ms}
      |> then(&if(note, do: Map.put(&1, :note, note), else: &1))

    Agent.update(st, &%{&1 | steps: [rec | &1.steps]})
    fail = "failed#{if r.code != nil, do: " (exit #{r.code})"}#{if note, do: ": #{note}"}"
    d.log.("[#{step}] #{if ok?(r), do: "ok", else: fail} · #{:erlang.float_to_binary(ms / 1000, decimals: 1)}s")
    r
  end

  defp exec_note(r, timeout_ms) do
    cond do
      r[:error] -> "error: #{r.error}"
      r.timed_out -> "timed out after #{round(timeout_ms / 1000)}s"
      r[:signal] -> "signal #{r.signal}"
      true -> nil
    end
  end

  defp prev_vals(%{st: st, values: values}) do
    case Agent.get(st, & &1.prev) do
      nil -> values
      p -> Map.put(values, "previous_ref", p)
    end
  end

  # After a rollback the live ref is the previous one: a health check templated on {ref} must test that, not the failed deploy's ref.
  defp rolled_back_vals(%{st: st} = c) do
    vals = prev_vals(c)

    case Agent.get(st, & &1.prev) do
      nil -> vals
      p -> if Map.has_key?(vals, "ref"), do: Map.put(vals, "ref", p), else: vals
    end
  end

  defp health(%{decl: decl, d: d} = c, label, vals) do
    if decl.health == nil do
      true
    else
      argv = Decl.build_argv(decl.health, vals)

      Enum.reduce_while(0..decl.health_retries, false, fn i, _ ->
        r = exec(c, "#{label}#{if i > 0, do: " retry #{i}"}", argv, decl.health_timeout_s * 1000, true)

        cond do
          ok?(r) ->
            {:halt, true}

          i < decl.health_retries ->
            d.sleep.(decl.health_interval_s * 1000)
            {:cont, false}

          true ->
            {:cont, false}
        end
      end)
    end
  end

  # runs the `previous` step; true when the run must not start (the rollback needs a ref it did not print)
  defp abort_for_previous?(%{decl: decl, values: values, st: st, d: d} = c) do
    needs_prev = decl.rollback != nil and Enum.any?(decl.rollback, &String.contains?(&1, "{previous_ref}"))

    if decl.previous do
      r = exec(c, "previous", Decl.build_argv(decl.previous, values), 30_000, true)
      ref = r.stdout |> String.trim() |> String.split("\n") |> hd() |> String.trim()

      cond do
        r.code == 0 and Regex.match?(Decl.ref_re(), ref) and not String.starts_with?(ref, "-") ->
          Agent.update(st, &%{&1 | prev: ref})
          d.log.("previous_ref = #{ref}")
          false

        needs_prev ->
          d.log.(
            "previous did not print a usable ref (#{JSON.encode!(String.slice(ref, 0, 60))}); not running: the rollback needs it"
          )

          true

        true ->
          d.log.("previous did not print a usable ref; continuing (the rollback does not use it)")
          false
      end
    else
      false
    end
  end

  defp finish(c, nil), do: result(c, "ok", nil)
  defp finish(%{decl: %{rollback: nil}} = c, failed_at), do: result(c, "failed", failed_at)

  defp finish(%{decl: decl, d: d} = c, failed_at) do
    d.log.("#{failed_at} failed: rolling back")
    rb = exec(c, "rollback", Decl.build_argv(decl.rollback, prev_vals(c)), decl.timeout_s * 1000, false)

    cond do
      not ok?(rb) -> result(c, "rollback_failed", failed_at)
      not health(c, "health after rollback", rolled_back_vals(c)) -> result(c, "rollback_failed", failed_at)
      true -> result(c, "rolled_back", failed_at)
    end
  end

  @doc "`✓ healthy` / `✗ health failed → rolled back` … one line for the post and the message."
  def outcome_line(title, r, has_health) do
    s = "#{max(1, round(r.ms / 1000))}s"
    hf = if r.failed_at == "health", do: "health failed", else: "failed"

    case r.outcome do
      "ok" ->
        "#{title} ✓ #{if has_health, do: "healthy", else: "done"} (#{s})"

      "rolled_back" ->
        "#{title} ✗ #{hf} → rolled back (#{s})"

      "rollback_failed" ->
        "#{title} ✗ #{hf}, ROLLBACK FAILED (#{s})"

      _ ->
        why =
          cond do
            r.failed_at == "previous" -> "not run (no previous ref)"
            true -> hf
          end

        "#{title} ✗ #{why}, no rollback (#{s})"
    end
  end
end
