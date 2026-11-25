defmodule Polianka.Harness do
  @moduledoc """
  What the edge needs from an agent harness, so a second harness can be added without touching the runtime
  (step 10). `Polianka.Harness.Jcode` implements it with today's `Jcode.Daemon` calls. The callback list is the
  process-lifecycle group of the call sites in the edge runtime; wire, models and home groups follow.

  `impl/1` picks the module from `opts[:harness]` and defaults to the jcode adapter, so a test passes a fake.
  """

  @type run :: String.t()

  @callback binary(opt :: String.t() | nil) :: String.t() | nil
  @callback stale_binary?(run, bin :: String.t() | nil) :: boolean
  @callback stale_sandbox(opts :: keyword) :: term
  @callback reap(run) :: term
  @callback note_lost(run, why :: String.t()) :: term
  @callback take_lost_note(run) :: term
  @callback lost_text(note :: map | nil) :: String.t() | nil
  @callback ghosts?(run) :: boolean
  @callback kill_ghosts(run) :: term
  @callback child_procs(run) :: [term]

  @doc "The harness module for `opts` (default the jcode adapter)."
  @spec impl(keyword | map) :: module
  def impl(opts) when is_list(opts), do: Keyword.get(opts, :harness) || Polianka.Harness.Jcode
  def impl(opts) when is_map(opts), do: Map.get(opts, :harness) || Polianka.Harness.Jcode
end
