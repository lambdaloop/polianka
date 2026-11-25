defmodule Polianka.Safe do
  @moduledoc """
  Run a function and fall back to a default if it fails, without hiding the failure.

  This replaces `try do ... rescue _ -> default end`. A bare rescue gives no trace of the
  error. `run/3` keeps the same fallback but logs a warning with the error and counts it in
  `Polianka.Counters` under `site`, so a fallback that fires over and over shows up in the
  health report and raises the hub alert.
  """
  require Logger

  @doc "Result of `fun.()`, or `default` if it raised, threw or exited (logged and counted)."
  def run(site, fun, default) when is_atom(site) and is_function(fun, 0) do
    fun.()
  rescue
    e -> failed(site, :error, e, default)
  catch
    kind, reason -> failed(site, kind, reason, default)
  end

  defp failed(site, kind, reason, default) do
    Polianka.Counters.crash(site, {kind, reason})
    Logger.warning("#{site}: #{kind} #{inspect(reason, limit: 8, printable_limit: 200)}; using fallback")
    default
  end
end
