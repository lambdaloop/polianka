defmodule Polianka.Edge.Router do
  @moduledoc """
  Routes an edge command to its topic's `Polianka.Edge.TopicEdge` by command family (step 10). Stateless: no process.
  `family/1` names the `Edge.Commands.*` family of an op, `topic_of/1` the topic whose serializer owns it.
  `enabled?/1` is the `:topic_edge` flag: off = the single runtime handles everything as before.
  """

  @family_atoms %{
    "Message" => :message,
    "Model" => :model,
    "Asks" => :asks,
    "Access" => :access,
    "Review" => :review,
    "Autonomy" => :autonomy,
    "Docs" => :docs,
    "Lifecycle" => :lifecycle
  }

  @doc "Command family of `cmd` (`:unknown` for an op nobody handles)."
  @spec family(map | String.t()) :: atom
  def family(%{"op" => op}), do: family(op)
  def family(op) when is_binary(op) do
    case Polianka.Edge.Commands.family(op) do
      nil -> :unknown
      mod -> Map.fetch!(@family_atoms, mod |> Module.split() |> List.last())
    end
  end

  def family(_), do: :unknown

  @doc "Topic of a command (`nil` when it names none)."
  @spec topic_of(map) :: String.t() | nil
  def topic_of(%{"topic" => t}) when is_binary(t), do: t
  def topic_of(_), do: nil

  @doc """
  Run `fun` (today's runtime call) in the command's topic serializer when `:topic_edge` is on for it, else inline.
  A serializer exit (timeout) is re-raised so the caller's `handle/2` catch answers as before.
  """
  @spec dispatch(map, (-> term)) :: term
  def dispatch(cmd, fun) do
    if enabled?(cmd) do
      case Polianka.Edge.TopicEdge.run(topic_of(cmd), fun, (Polianka.Config.get(:runtime_call_ms) || 5_000) + 1_000) do
        {:ok, r} -> r
        {:error, {:exit, e}} -> exit(e)
        {:error, :no_supervisor} -> fun.()
        {:error, e} -> %{"accepted" => false, "error" => "topic edge: #{inspect(e, limit: 5)}"}
      end
    else
      fun.()
    end
  end

  @doc "Is the per-topic edge on for the command's topic?"
  @spec enabled?(map) :: boolean
  def enabled?(cmd) do
    case topic_of(cmd) do
      nil -> false
      t -> Polianka.Flags.on?(t, :topic_edge)
    end
  end
end
