defmodule Polianka.LedgerStore do
  @moduledoc """
  The fold contract of the ledger (implemented by `Polianka.Root.Ledger`): ledger lines go in,
  a fold with entries comes out. Tests replace it with `Polianka.LedgerStoreMock` (Mox).
  """

  @type line :: map()
  @type fold :: map()

  @doc "Fold ledger lines into entries."
  @callback fold_lines([line()]) :: fold()

  @doc "The entries of a fold, in order."
  @callback entries(fold()) :: [map()]

  @doc "Entries in force for a node `%{id, ancestors, mode}` in the given statuses."
  @callback effective(fold(), node :: map(), statuses :: [String.t()]) :: [map()]

  @doc "Merge new lines into the existing lines."
  @callback merge_lines([line()], [line()]) :: [line()]

  @doc "Highest minted topic entry number: `%{\"topic_n\" => n}`."
  @callback hwm([line()]) :: map()

  @doc "Keep at most `cap` lines without losing any entry's current state."
  @callback refold_lines([line()], cap :: pos_integer()) :: [line()]
end
