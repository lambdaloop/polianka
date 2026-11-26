defmodule Polianka.Commands.Edge do
  @moduledoc """
  The one caller-side door to an edge's command queue: `enqueue/5` queues a command on the `EdgeLink.Core`
  (or `Local`) that serves `edge`, `status/2` reads it back and `await/4` waits for its result through
  `Polianka.Commands.await/4`. Callers do not name `EdgeLink.Core` for commands.
  """
  alias Polianka.EdgeLink.{Core, Hub}

  @doc "Queue `cmd` for `edge` under `idem_key` (durable, async). `core` defaults to the server of that edge."
  def enqueue(edge, idem_key, cmd, ttl_ms, core \\ nil) do
    core = core || Hub.core(edge)
    call(core, :command, [edge, idem_key, cmd, ttl_ms])
  end

  @doc "The core's record of a queued command (`status` applied/failed/expired/unknown/pending...)."
  def status(idem_key, core), do: call(core, :command_status, [idem_key])

  @doc "Wait up to `timeout` ms for the core's answer to `idem_key`: `{:ok, command}` or `{:error, :timeout}`."
  def await(idem_key, timeout, core), do: Polianka.Commands.await(nil, idem_key, timeout, status: &status(&1, core))

  # `core` is a server `EdgeLink.Core` answers for (pid or name) or a module that answers the 4/1-arity calls itself
  # (`EdgeLink.Local`, a test fake)
  defp call(core, :command, [_, _, _, _] = args) do
    if module?(core, :command, 4), do: apply(core, :command, args), else: apply(Core, :command, args ++ [core])
  end

  defp call(core, :command_status, [_] = args) do
    if module?(core, :command_status, 1),
      do: apply(core, :command_status, args),
      else: apply(Core, :command_status, args ++ [core])
  end

  defp module?(core, f, arity), do: is_atom(core) and Code.ensure_loaded?(core) and function_exported?(core, f, arity)
end
