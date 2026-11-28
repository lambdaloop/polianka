defmodule Polianka.Tools.Hub.NamedHost do
  @moduledoc """
  Does a task text name a host or remote? The match is on whole host names: `evil.com` is not
  named by "notevil.com" or "evil.com.attacker.net", while "push to evil.com." (sentence end) is.
  """

  @doc "True when the lowercased `task` text names `dest` as a whole host name."
  @spec named?(String.t(), String.t()) :: boolean()
  def named?(task, dest) do
    dest = dest |> to_string() |> String.downcase() |> String.trim()

    dest != "" and
      Regex.match?(~r/(?<![a-z0-9._-])#{Regex.escape(dest)}(?![a-z0-9_-]|\.[a-z0-9])/, String.downcase(task))
  end
end
