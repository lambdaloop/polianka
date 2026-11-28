defmodule Polianka.Boundary.Events do
  @moduledoc """
  One struct per event type that other code reads: `input.received`, `input.delivered`,
  `session.status` and `command.*`. `build/2` takes the (already upcast, string-keyed) payload map.
  Known fields are atom keys, everything else stays in `extra`. A missing required field is
  `{:error, {:missing, key}}`. Types without a struct keep their payload map.
  """
  alias Polianka.Boundary.Parse

  defmodule InputReceived do
    @moduledoc "`input.received`: a message recorded for session `node`."
    @enforce_keys [:node, :extra]
    defstruct [
      :node,
      :actor,
      :kind,
      :via,
      :cmd_id,
      :reason,
      :text,
      :text_excerpt,
      :chars,
      :from,
      :as,
      :streaming_behavior,
      extra: %{}
    ]

    @type t :: %__MODULE__{}
  end

  defmodule InputDelivered do
    @moduledoc "`input.delivered`: the hand-off of an input to the daemon was confirmed."
    @enforce_keys [:node, :extra]
    defstruct [:node, :cmd_id, :msg_id, :at, :how, :disposition, :behind, :dropped, :reason, extra: %{}]
    @type t :: %__MODULE__{}
  end

  defmodule SessionStatus do
    @moduledoc "`session.status`: a partial update of a session row (every field optional)."
    @enforce_keys [:extra]
    defstruct [
      :node,
      :status,
      :status_detail,
      :status_reason,
      :model,
      :thinking,
      :waiting_on,
      :next_step,
      :report_at,
      :report_reason,
      :report_takeaway,
      :autonomy_effective,
      :pending_inputs_count,
      :context_tokens,
      :context_window,
      :cost_usd,
      extra: %{}
    ]

    @type t :: %__MODULE__{}
  end

  defmodule Command do
    @moduledoc "`command.*` (e.g. `command.expired`)."
    @enforce_keys [:extra]
    defstruct [:cmd_id, :node, :reason, extra: %{}]
    @type t :: %__MODULE__{}
  end

  @specs %{
    "input.received" =>
      {InputReceived, ~w(node actor kind via reason cmd_id text text_excerpt chars from as streaming_behavior),
       ~w(node)},
    "input.delivered" => {InputDelivered, ~w(node cmd_id msg_id at how disposition behind dropped reason), ~w(node)},
    "session.status" =>
      {SessionStatus,
       ~w(node status status_detail status_reason model thinking waiting_on next_step report_at report_reason
          report_takeaway autonomy_effective pending_inputs_count context_tokens context_window cost_usd), []}
  }

  @spec build(String.t(), term()) :: {:ok, term()} | {:error, term()}
  def build("command." <> _, %{} = p), do: struct_of(Command, ~w(cmd_id node reason), [], p)

  def build(type, %{} = p) do
    case @specs do
      %{^type => {mod, keys, req}} -> struct_of(mod, keys, req, p)
      _ -> {:ok, p}
    end
  end

  def build(_, p), do: {:ok, p}

  defp struct_of(mod, keys, required, p) do
    p = Parse.stringify(p)

    case Enum.find(required, &is_nil(p[&1])) do
      nil ->
        {fields, extra} = Parse.split(mod, p, keys)
        {:ok, struct!(mod, Map.put(fields, :extra, extra))}

      k ->
        {:error, {:missing, k}}
    end
  end
end
