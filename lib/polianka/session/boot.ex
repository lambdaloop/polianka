defmodule Polianka.Session.Boot do
  @moduledoc """
  Node boot: reattach live sessions in staggered batches (at most 5 every
  100 ms, so a restart with hundreds of sessions never stampedes jcode or the
  disk), after a sweep of this edge's orphan daemons (`Jcode.Daemon.sweep/3`).
  """
  alias Polianka.Jcode.Daemon

  @batch 5
  @every_ms 100

  @doc """
  `specs`: session option keyword lists (each with `:id` and `:run`).
  `opts`: `:root` (run dir prefix to sweep), `:start` (fun, default
  `Session.Supervisor.start/1`), `:batch`, `:every_ms`, `:edge`.
  Returns `%{started: [...], killed: [...]}`.
  """
  def reattach(specs, opts \\ []) do
    killed = if opts[:root], do: Daemon.sweep(opts[:root], Enum.map(specs, & &1[:run]), edge: opts[:edge]), else: []
    start = opts[:start] || (&Polianka.Session.Supervisor.start/1)
    started = stagger(specs, start, opts[:batch] || @batch, opts[:every_ms] || @every_ms)
    %{started: started, killed: killed}
  end

  @doc "Apply `fun` to `items` in batches of `batch`, one batch per `every_ms`."
  def stagger(items, fun, batch \\ @batch, every_ms \\ @every_ms) do
    items
    |> Enum.chunk_every(batch)
    |> Enum.with_index()
    |> Enum.flat_map(fn {chunk, i} ->
      if i > 0, do: Process.sleep(every_ms)
      Enum.map(chunk, fun)
    end)
  end
end
