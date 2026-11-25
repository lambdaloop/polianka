defmodule Polianka.Access.Policy do
  @moduledoc """
  Pure access policy: the one network rank table and the comparisons built on it.
  """

  @rank %{"off" => 0, "hub-only" => 1, "on" => 2}

  @doc "Network levels, narrowest first."
  def levels, do: ~w(off hub-only on)

  @doc "Is `n` a known network level?"
  def level?(n), do: Map.has_key?(@rank, n)

  @doc "Rank of a network level; unknown levels rank `default` (0 = narrowest)."
  def rank(n, default \\ 0), do: Map.get(@rank, n, default)

  @doc "The wider of two network settings (nil, off, hub-only, on)."
  def wider(nil, b), do: b
  def wider(a, nil), do: a
  def wider(a, b), do: if(rank(b) > rank(a), do: b, else: a)

  @doc "Does `want` exceed `have`?"
  def wider?(want, have), do: rank(want) > rank(have)
end
