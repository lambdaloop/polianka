defmodule Polianka.Root.Timed do
  @moduledoc """
  Timing of Root.Server work (SlowLog kind `:root_call`, 100 ms): `call/2` runs and reports a duration,
  `view_async/3` builds a reply in a task so a large view never holds the server loop.
  """
  def call(what, f) do
    t0 = System.monotonic_time(:millisecond)

    try do
      f.()
    after
      ms = System.monotonic_time(:millisecond) - t0
      :telemetry.execute([:polianka, :root, :call], %{ms: ms}, %{call: what})
    end
  end

  def view_async(from, build, run_task), do: run_task.(fn -> GenServer.reply(from, call(:root_view, build)) end)
end
