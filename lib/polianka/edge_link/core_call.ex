defmodule Polianka.EdgeLink.CoreCall do
  @moduledoc """
  Calls `Polianka.EdgeLink.Core` without blocking the caller.

  A named core between its exit and its supervisor's restart answers `noproc` at once. The message never reached
  it, so the caller gets `{:error, {:down, :noproc}}` and retries on its own timers: the command queue retries
  transient errors and holds answers to asks patiently. Each such answer is counted in `Polianka.Counters` as
  `edge_core_noproc` (/health), so a core that keeps dropping out shows up.
  """

  @doc false
  def call(core, msg, timeout) do
    GenServer.call(core, msg, timeout)
  catch
    :exit, {:noproc, _} when is_atom(core) ->
      Polianka.Counters.fallback(:edge_core_noproc, core)
      {:error, {:down, :noproc}}

    :exit, {:timeout, _} ->
      {:error, :timeout}

    :exit, {r, _} ->
      {:error, {:down, r}}
  end
end
