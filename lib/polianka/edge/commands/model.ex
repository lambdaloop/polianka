defmodule Polianka.Edge.Commands.Model do
  @moduledoc "Pure part of the `set_model`/`set_thinking_level` family (step 10)."
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Edge.Commands.Model
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.Rpc

  @doc "The rpc body of a model or thinking-level command."
  @spec request(String.t(), map) :: map
  def request(op, c),
    do: Map.merge(c["args"] || %{}, Map.take(c, ~w(provider modelId model level))) |> Map.put("type", op)

  @doc "Every op this family owns."
  @spec ops() :: [String.t()]
  def ops, do: ["set_model", "set_thinking_level"]

  @doc "Apply the command (its `op` is one of `ops/0`) to the runtime state: `{reply, state}`."
  @spec apply(map, map) :: {map, map}
  def apply(%{"op" => op} = c, st) when op in ["set_model", "set_thinking_level"], do: do_set_model(op, c, st)

  defp do_set_model(op, c, st) when op in ["set_model", "set_thinking_level"] do
    r = Model.request(op, c)

    Models.record_choice(st, c, r, fn st, r2 ->
      Answers.with_live(c, st, fn s -> Runtime.run(st, fn -> Rpc.rpc(st, s, r2) end) end)
    end)
  end
end
