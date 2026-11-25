defmodule Polianka.Access.Parity do
  @moduledoc """
  Old path against new path while the `:access_record` flag is rolled out (step 13).

  `report(:access, key, old, new)` compares the write list (or any value) the old code computed with
  the one the record gives. Equal: `:same`. Different: a warning in the log and `{:diff, old, new}`,
  so a topic with the flag on shows every case where the two disagree. Removed with the flag.
  """
  require Logger

  @spec report(atom, term, term, term) :: :same | {:diff, term, term}
  def report(area, key, old, new) do
    if norm(old) == norm(new) do
      :same
    else
      Logger.warning("parity #{area} #{inspect(key)}: old #{inspect(old)} new #{inspect(new)}")
      {:diff, old, new}
    end
  end

  defp norm(l) when is_list(l), do: l |> Enum.uniq() |> Enum.sort()
  defp norm(x), do: x
end
