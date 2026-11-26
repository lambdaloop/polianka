defmodule Polianka.Edge.Router do
  @moduledoc """
  Routes an edge command to its topic's `Polianka.Edge.TopicEdge` by command family (step 10). Stateless: no process.
  `family/1` names the `Edge.Commands.*` family of an op, `topic_of/1` the topic whose serializer owns it.
  `enabled?/1` is the `:topic_edge` flag: off = the single runtime handles everything as before.
  """

  @families %{
    message: ~w(rpc send),
    model: ~w(set_model set_thinking_level),
    asks: ~w(answer_ask broker_answer),
    lifecycle: ~w(spawn complete_session kill resume pause close_topic reopen_session handoff handoff_note release delegate adopt relaunch_root relaunch_stale),
    autonomy: ~w(pause_all set_autonomy set_mode),
    access: ~w(set_access auto_add grant write_files topic_settings),
    review: ~w(request_review review_result),
    docs: ~w(edit_doc doc_get revert_commit watch_ctl intent_resolve transcript_pull subagent_pull studio_undo ledger presence presence_ping)
  }
  @by_op for {fam, ops} <- @families, op <- ops, into: %{}, do: {op, fam}

  @doc "Command family of `cmd` (`:unknown` for an op nobody handles)."
  @spec family(map | String.t()) :: atom
  def family(%{"op" => op}), do: family(op)
  def family(op) when is_binary(op), do: Map.get(@by_op, op, :unknown)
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
