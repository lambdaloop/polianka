defmodule Polianka.Boundary.EdgeRun do
  @moduledoc """
  Boundary parser for the running-command state of `Polianka.EdgeLink.Client` (`cmd_run`).
  A client that was hot-loaded keeps the state of the code before: `nil` (no command running)
  or one `{id, pid, ref}` tuple. Today's shape is `%{ref => {id, pid, key}}`. `parse_cmd_run/1`
  reads every shape as today's, never raises.
  """

  @type run :: %{optional(reference()) => {term(), pid(), term()}}

  @spec parse_cmd_run(term()) :: {:ok, run()} | {:error, {:unreadable, atom()}}
  def parse_cmd_run(nil), do: {:ok, %{}}

  def parse_cmd_run(run) when is_map(run) and not is_struct(run) do
    if Enum.all?(run, fn {ref, v} -> is_reference(ref) and match?({_, _, _}, v) end),
      do: {:ok, run},
      else: {:error, {:unreadable, :cmd_run_entry}}
  end

  def parse_cmd_run({id, pid, ref}) when is_pid(pid) and is_reference(ref), do: {:ok, %{ref => {id, pid, :global}}}
  def parse_cmd_run(_), do: {:error, {:unreadable, :cmd_run}}
end
