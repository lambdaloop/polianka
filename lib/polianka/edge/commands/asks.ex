defmodule Polianka.Edge.Commands.Asks do
  @moduledoc "Pure decision of the `answer_ask` family (step 10): who may answer which card."

  alias Polianka.Edge.Runtime.Confirm

  @doc "Merged argument map of an answer_ask command."
  @spec args(map) :: map
  def args(c), do: Map.merge(c["args"] || %{}, Map.take(c, ~w(ask option text answers)))

  @doc "What to do with the answer: `:answer`, `:broker` or `{:error, msg}`. `broker?` says the card is a broker card."
  @spec decide(map, map, boolean) :: :answer | :broker | {:error, String.t()}
  def decide(c, a, broker?) do
    cls = get_in(a, ["ask_record", "irreversible_class"]) || a["irreversible_class"]
    human = c["actor"] in ["human", "lili"]
    grant = Confirm.grant_answer?(a)
    delegated = a["actor"] == "manager" and a["via"] == "delegation"
    opt = a["option"] || a["answer"]

    cond do
      grant and not human -> {:error, "refused: grant_needs_lili: only Lili creates standing grants"}
      cls == "access" and project_root_auto?(a) and not grant -> :answer
      cls in ["access", "action"] and not human and not delegated -> {:error, "refused: #{cls}_needs_lili"}
      cls == "action" and opt != nil and to_string(opt) not in Polianka.Actions.Server.answer_options() ->
        {:error, "invalid_args: option must be one of #{Enum.join(Polianka.Actions.Server.answer_options(), ", ")}"}
      broker? -> :broker
      true -> :answer
    end
  end

  defp project_root_auto?(a), do: a["actor"] == Polianka.ProjectRoots.auto_by() and a["via"] == "project_root"
end
