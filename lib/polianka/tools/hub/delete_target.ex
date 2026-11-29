defmodule Polianka.Tools.Hub.DeleteTarget do
  @moduledoc """
  The path rule of a delete gate: a target is acceptable when it is absolute, free of `..`, not
  the root, and lies inside one of the session's own directories or one its task names.
  """

  @doc "Is `t` inside `own` (the session's dirs) or `named` (paths its task names)?"
  def ok?(t, own, named) do
    String.starts_with?(t, "/") and not Polianka.PathSafe.dotdot?(t) and t != "/" and
      (Enum.any?(own, &under?(t, &1)) or Enum.any?(named, &Polianka.PathSafe.under?(String.downcase(t), &1)))
  end

  # /tmp itself is not a target, only what lies inside it
  defp under?(p, "/tmp"), do: String.starts_with?(p, "/tmp/")
  defp under?(p, d), do: Polianka.PathSafe.under?(p, d)
end
