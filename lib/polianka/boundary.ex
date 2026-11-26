defmodule Polianka.Boundary do
  @moduledoc """
  What to do when a boundary parser (`Polianka.Boundary.*`) cannot read its input.

  The parsers return `{:error, reason}` instead of raising. The caller still falls
  back to a safe value, but it calls `rejected/3` first, so the bad shape is logged
  with the input and counted in `Polianka.Counters` instead of passing unseen.
  """
  require Logger

  @doc "Log a rejected input and count it under `site`; returns `:ok`."
  def rejected(site, input, reason) when is_atom(site) do
    Polianka.Counters.fallback(site, reason)

    Logger.warning(
      "#{site}: unreadable input #{inspect(input, limit: 6, printable_limit: 120)} (#{inspect(reason)}); using the fallback"
    )

    :ok
  end
end
