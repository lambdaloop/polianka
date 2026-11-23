defmodule Polianka.Pi.Adapter do
  @moduledoc """
  Runs one Node pi host (`pi-adapter/host.mjs`) as an OS process. The owner is
  this small process, not `Pi.Conn`, so a crash of either side is just a
  monitor message. Output goes to `:log` (appended). `stop/1` sends SIGTERM,
  then SIGKILL after 3 s. The process exits `{:adapter_exit, status}` when the
  host exits.
  """
  use GenServer, restart: :temporary

  def start(opts), do: GenServer.start(__MODULE__, opts)

  @doc """
  Linked to the caller (`Pi.Conn` traps exits). If the owner is killed, this
  process dies with it, the port closes, and the host (started with
  `--exit-on-stdin-eof`) exits on stdin EOF, so no orphaned Node host.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def os_pid(pid), do: GenServer.call(pid, :os_pid)
  def stop(pid), do: GenServer.cast(pid, :stop)

  @doc "SIGTERM (SIGKILL after 3 s) and wait until the host has exited."
  def stop_wait(pid, timeout \\ 5_000) do
    GenServer.call(pid, :stop_wait, timeout)
  catch
    :exit, _ -> :ok
  end

  @doc "Kill the host (SIGKILL), as a crash would."
  def kill(pid), do: GenServer.cast(pid, :kill)

  @impl true
  def init(opts) do
    cmd = Keyword.fetch!(opts, :cmd)
    env = for {k, v} <- Keyword.get(opts, :env, []), do: {to_charlist(k), v && to_charlist(v)}

    try do
      cd = if opts[:cd], do: [cd: to_charlist(opts[:cd])], else: []

      port =
        Port.open({:spawn_executable, cmd}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: Keyword.get(opts, :args, []),
          env: env
        ] ++ cd)

      {:os_pid, os} = Port.info(port, :os_pid)

      log =
        case opts[:log] && File.open(opts[:log], [:append, :binary]) do
          {:ok, fd} -> fd
          _ -> nil
        end

      {:ok, %{port: port, os: os, log: log, waiters: []}}
    rescue
      e -> {:stop, {:launch_failed, Exception.message(e)}}
    end
  end

  @impl true
  def handle_call(:os_pid, _f, st), do: {:reply, st.os, st}

  def handle_call(:stop_wait, from, st) do
    {:noreply, st} = handle_cast(:stop, st)
    {:noreply, %{st | waiters: [from | st.waiters]}}
  end

  @impl true
  def handle_cast(:stop, st) do
    System.cmd("kill", ["-TERM", "#{st.os}"], stderr_to_stdout: true)
    Process.send_after(self(), :kill, 3_000)
    {:noreply, st}
  end

  def handle_cast(:kill, st), do: handle_info(:kill, st)

  @impl true
  def handle_info(:kill, st) do
    System.cmd("kill", ["-KILL", "#{st.os}"], stderr_to_stdout: true)
    {:noreply, st}
  end

  def handle_info({port, {:data, d}}, %{port: port} = st) do
    if st.log, do: IO.binwrite(st.log, d)
    {:noreply, st}
  end

  def handle_info({port, {:exit_status, s}}, %{port: port} = st) do
    for w <- st.waiters, do: GenServer.reply(w, :ok)
    {:stop, {:shutdown, {:adapter_exit, s}}, st}
  end
  def handle_info(_, st), do: {:noreply, st}

  @signals %{1 => "SIGHUP", 2 => "SIGINT", 3 => "SIGQUIT", 4 => "SIGILL", 6 => "SIGABRT", 7 => "SIGBUS",
             8 => "SIGFPE", 9 => "SIGKILL", 11 => "SIGSEGV", 13 => "SIGPIPE", 15 => "SIGTERM"}

  @doc """
  Names how a host died (B83): a port reports a signal death as 128 + signo,
  which read as an anonymous exit code. `{:adapter_exit, s}` or a bare status.
  """
  def describe_exit({:shutdown, {:adapter_exit, s}}), do: describe_exit(s)
  def describe_exit({:adapter_exit, s}), do: describe_exit(s)
  def describe_exit(0), do: "exited normally"
  def describe_exit(s) when is_integer(s) and s > 128 and s < 160 do
    n = s - 128
    "killed by #{Map.get(@signals, n, "signal")} (signal #{n})"
  end
  def describe_exit(s) when is_integer(s), do: "exited with code #{s}"
  def describe_exit(other), do: "ended: #{inspect(other)}"
end
