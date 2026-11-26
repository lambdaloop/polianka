defmodule Polianka.Edge.Commands.Asks do
  @moduledoc "Pure decision of the `answer_ask` family (step 10): who may answer which card."

  alias Polianka.Actions.Server, as: Actions
  alias Polianka.Edge.Runtime.Confirm
  alias Polianka.ProjectRoots

  @doc "Merged argument map of an answer_ask command."
  @spec args(map) :: map
  def args(c), do: Map.merge(c["args"] || %{}, Map.take(c, ~w(ask option text answers)))

  @doc "What to do with the answer: `:answer`, `:broker` or `{:error, msg}`. `broker?` says the card is a broker card."
  @spec decide(map, map, boolean) :: :answer | :broker | {:error, String.t()}
  def decide(c, a, broker?) do
    cls = get_in(a, ["ask_record", "irreversible_class"]) || a["irreversible_class"]

    with :ok <- check_grant(c, a),
         :ok <- check_class(c, a, cls),
         :ok <- check_option(a, cls) do
      if broker? and not auto_access?(a, cls), do: :broker, else: :answer
    else
      :auto -> :answer
      {:error, _} = e -> e
    end
  end

  # grant answers (and grant_* options) come only from a human
  defp check_grant(c, a), do: if(Confirm.grant_answer?(a) and not human?(c), do: {:error, "refused: grant_needs_lili: only Lili creates standing grants"}, else: :ok)

  # option C: an access card inside the topic's approved project roots is answered by core itself
  defp check_class(c, a, cls) do
    cond do
      auto_access?(a, cls) and not Confirm.grant_answer?(a) -> :auto
      cls in ["access", "action"] and not human?(c) and not delegated?(a) -> {:error, "refused: #{cls}_needs_lili"}
      true -> :ok
    end
  end

  defp check_option(a, "action") do
    opt = a["option"] || a["answer"]
    known = Actions.answer_options()
    if opt != nil and to_string(opt) not in known, do: {:error, "invalid_args: option must be one of #{Enum.join(known, ", ")}"}, else: :ok
  end

  defp check_option(_, _), do: :ok

  defp human?(c), do: c["actor"] in ["human", "lili"]
  defp delegated?(a), do: a["actor"] == "manager" and a["via"] == "delegation"
  defp auto_access?(a, cls), do: cls == "access" and a["actor"] == ProjectRoots.auto_by() and a["via"] == "project_root"
end
