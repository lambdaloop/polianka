defmodule Polianka.Bg do
  @moduledoc """
  Fire-and-forget work under `Polianka.Tasks` (audit R5): never a bare `Task.start`/`spawn`.
  The child is supervised (shut down with the app) and an abnormal exit is logged with its label
  instead of vanishing. Falls back to an unlinked process only when the supervisor is not running
  (unit tests that do not start the app); the logging wrapper is the same.
  """
  require Logger

  @doc "Run `fun` (or `{m, f, a}`) in the background. Returns `{:ok, pid}`."
  def start(label, fun) when is_function(fun, 0) do
    run = fn -> guarded(label, fun) end

    case Process.whereis(Polianka.Tasks) do
      nil -> {:ok, spawn(run)}
      _ -> Task.Supervisor.start_child(Polianka.Tasks, run)
    end
  end

  def start(label, {m, f, a}), do: start(label, fn -> apply(m, f, a) end)

  @doc false
  def guarded(label, fun) do
    fun.()
  catch
    kind, reason ->
      Logger.error("background task #{label} crashed: " <> Exception.format(kind, reason, __STACKTRACE__))
      :erlang.raise(kind, reason, __STACKTRACE__)
  end
end
