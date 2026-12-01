defmodule Polianka.PortCmd do
  @moduledoc """
  Run an OS command under MuonTrap without the per-chunk acks of `MuonTrap.cmd/3`.

  `MuonTrap.cmd/3` acks every output chunk to its port. When the command exits right after its last
  chunk, that ack write fails with `:epipe`; the port sends that as an exit signal and the linked
  caller dies. A `rescue` cannot catch an exit signal. Here output is acked only once half of
  `:stdio_window` bytes are unacknowledged, so a normal short command writes to the port only to close
  it. Same options (including `:into`), timeout and kill behaviour as `MuonTrap.cmd/3`.

  Returns `{collected, status}`, or `{collected, :timeout}` when the `:timeout` (ms, required) passes
  first. `collected` is `""` unless `:into` names another Collectable.
  """

  # Bytes the port may hold unacknowledged. Far above any normal output, so acks are rarely sent.
  @stdio_window 1_073_741_824

  @doc "Run `cmd` with `args` and MuonTrap `opts` (`:into`, `:timeout`, ...) and return `{collected, status}`."
  def cmd(cmd, args, opts) do
    opts = Keyword.put_new(opts, :stdio_window, @stdio_window)
    options = MuonTrap.Options.validate(:cmd, cmd, args, opts)
    {initial, fun} = Collectable.into(options.into)
    timer_msg = {:timeout, make_ref()}
    timer = Process.send_after(self(), timer_msg, Keyword.fetch!(opts, :timeout))
    window = Keyword.fetch!(opts, :stdio_window)

    try do
      port =
        Port.open(
          {:spawn_executable, to_charlist(MuonTrap.Port.muontrap_path())},
          MuonTrap.Port.port_options(options, ["--capture-output"])
        )

      collect(port, initial, fun, 0, timer_msg, window)
    catch
      kind, reason ->
        fun.(initial, :halt)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      {acc, status} -> {fun.(acc, :done), status}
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

  defp collect(port, acc, fun, unacked, timer_msg, window) do
    receive do
      {^port, {:data, data}} ->
        unacked = unacked + byte_size(data)
        acc = fun.(acc, {:cont, data})

        if unacked >= div(window, 2) do
          MuonTrap.Port.report_bytes_handled(port, unacked)
          collect(port, acc, fun, 0, timer_msg, window)
        else
          collect(port, acc, fun, unacked, timer_msg, window)
        end

      {^port, {:exit_status, status}} ->
        {acc, status}

      ^timer_msg ->
        Port.close(port)
        {acc, :timeout}
    end
  end
end
