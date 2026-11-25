defmodule Polianka.Subcall.Costs do
  @moduledoc """
  Sub-call cost accounting by purpose and model (port of SubcallLedger in subcall.ts; core §5). Pure:
  `run/3` returns the result and the updated accumulator.
  """
  alias Polianka.Subcall

  defstruct by_purpose: %{}, by_model: %{}

  @type t :: %__MODULE__{by_purpose: map(), by_model: map()}

  def new, do: %__MODULE__{}

  def add(%__MODULE__{} = c, purpose, model, usage, cost_usd, ok? \\ true) do
    p = Map.get(c.by_purpose, purpose, %{calls: 0, failed: 0, cost_usd: 0, input: 0, output: 0})

    p = %{p | calls: p.calls + 1, failed: p.failed + if(ok?, do: 0, else: 1), cost_usd: p.cost_usd + cost_usd,
              input: p.input + ((usage && usage[:input]) || 0), output: p.output + ((usage && usage[:output]) || 0)}

    %{c | by_purpose: Map.put(c.by_purpose, purpose, p), by_model: Map.update(c.by_model, model, cost_usd, &(&1 + cost_usd))}
  end

  @doc "Run a sub-call and record it (also on failure, except :no_model). `{result, costs}`."
  def run(%__MODULE__{} = c, req, deps \\ []) do
    case Subcall.run(req, deps) do
      {:ok, r} = ok ->
        {ok, add(c, r.purpose, r.model, r.usage, r.cost_usd, true)}

      {:error, %{code: :no_model}} = err ->
        {err, c}

      {:error, e} = err ->
        models = Keyword.get_lazy(deps, :models, &Polianka.Subcall.Models.available/0)

        {label, cost} =
          case Subcall.resolve_model(models, req[:model]) do
            {:ok, m} -> {Subcall.label(m), if(e.usage, do: Subcall.cost_of(m, e.usage), else: 0)}
            _ -> {to_string(req[:model]), 0}
          end

        {err, add(c, req[:purpose], label, e.usage, cost, false)}
    end
  end

  def total(%__MODULE__{by_purpose: p}), do: p |> Map.values() |> Enum.map(& &1.cost_usd) |> Enum.sum()
end
