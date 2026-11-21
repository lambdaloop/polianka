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
  def os_pid(pid), do: GenServer.call(pid, :os_pid)
  def stop(pid), do: GenServer.cast(pid, :stop)

  @doc "Kill the host (SIGKILL), as a crash would."
  def kill(pid), do: GenServer.cast(pid, :kill)

  @impl true
  def init(opts) do
    cmd = Keyword.fetch!(opts, :cmd)
    env = for {k, v} <- Keyword.get(opts, :env, []), do: {to_charlist(k), v && to_charlist(v)}

    port =
      Port.open({:spawn_executable, cmd}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: Keyword.get(opts, :args, []),
        env: env
      ])

    {:os_pid, os} = Port.info(port, :os_pid)
    log = opts[:log] && File.open!(opts[:log], [:append, :binary])
    {:ok, %{port: port, os: os, log: log}}
  end

  @impl true
  def handle_call(:os_pid, _f, st), do: {:reply, st.os, st}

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

  def handle_info({port, {:exit_status, s}}, %{port: port} = st), do: {:stop, {:shutdown, {:adapter_exit, s}}, st}
  def handle_info(_, st), do: {:noreply, st}
end
