defmodule Polianka.Persist.Parity do
  @moduledoc """
  File against db while a `persist_<kind>_db` flag soaks. `report(:persist, key, file, db)` is
  `:same` or logs a warning and returns `{:diff, file, db}`. Removed with the flags.
  """
  @spec report(atom, term, term, term) :: :same | {:diff, term, term}
  def report(area, key, file, db), do: Polianka.Access.Parity.report(area, key, file, db)
end
