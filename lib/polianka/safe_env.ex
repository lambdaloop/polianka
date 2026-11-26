defmodule Polianka.SafeEnv do
  @moduledoc """
  Environment for helper programs the node spawns (`realpath`, `kill`, `du`, `cp`, `rm`, a login shell).

  They inherit the node's environment, which carries the release cookie, the endpoint secret and the
  edge token. None of them needs these, so `System.cmd/3` gets them unset. Add extra variables with
  `env/1`; `nil` values unset a variable.
  """

  @sensitive ~w(RELEASE_COOKIE SECRET_KEY_BASE POLIANKA_EDGE_TOKEN)

  @doc "The sensitive variable names the node never passes to helper programs."
  def sensitive, do: @sensitive

  @doc "`env:` option value for `System.cmd/3`: sensitive variables unset, then `extra`."
  def env(extra \\ []), do: Enum.map(@sensitive, &{&1, nil}) ++ extra
end
