defmodule Polianka.Boundary.Parse do
  @moduledoc """
  Shared parts of the boundary parsers (`Polianka.Boundary.*`): counting parse errors, the
  `:parse_strict` switch per boundary, and splitting a map into known fields and `extra`.

  A parse error emits `[:polianka, :parse, :error]` telemetry with `%{kind, key}`. `Polianka.Counters`
  counts it as `parse_error:<kind>:<key>`, which `/status` shows under `counters`.
  `:parse_strict` is a `Polianka.Flags` flag whose topic is the boundary kind (`"edge_frame"`,
  `"jcode_frame"`, ...): off, a call site keeps using the raw value when the parser refuses it
  (shadow mode); on, it drops it.
  """

  @doc "Count a parse error of `kind` (atom) caused by `reason` (`{:missing, key}` names the key)."
  @spec error(atom(), term()) :: :ok
  def error(kind, reason) when is_atom(kind) do
    Polianka.Counters.ensure()
    :telemetry.execute([:polianka, :parse, :error], %{count: 1}, %{kind: kind, key: key(reason)})
    :ok
  end

  @doc "Run `parse` on `input`; a refusal is counted. Returns the parser's result unchanged."
  @spec check(atom(), term(), (term() -> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def check(kind, input, parse) do
    case parse.(input) do
      {:error, r} = e ->
        error(kind, r)
        e

      ok ->
        ok
    end
  end

  @doc "Is `:parse_strict` on for the boundary `kind`?"
  @spec strict?(atom()) :: boolean()
  def strict?(kind), do: Polianka.Flags.on?(Atom.to_string(kind), :parse_strict)

  @doc "Keys of `m` as strings."
  @spec stringify(map()) :: %{optional(term()) => term()}
  def stringify(m), do: Map.new(m, fn {k, v} -> {if(is_atom(k), do: Atom.to_string(k), else: k), v} end)

  @doc """
  `{fields, extra}`: the `keys` of the string-keyed `m` as fields of the struct `mod` (atom keys taken
  from the struct itself, never made from input), the rest as `extra`.
  """
  @spec split(module(), map(), [String.t()]) :: {%{atom() => term()}, %{String.t() => term()}}
  def split(mod, m, keys) do
    atoms = Map.new(Map.keys(struct(mod, %{})), &{Atom.to_string(&1), &1})
    {Map.new(keys, fn k -> {Map.fetch!(atoms, k), m[k]} end), Map.drop(m, keys)}
  end

  defp key({:missing, k}) when is_binary(k), do: k
  defp key(:not_a_map), do: "(not a map)"
  defp key(r) when is_atom(r), do: Atom.to_string(r)
  defp key(r), do: inspect(r, limit: 4, printable_limit: 40)
end
