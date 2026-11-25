defmodule Polianka.Boundary.Event do
  @moduledoc """
  Boundary parser for committed events as the topic process hands them to consumers
  (`{:appended, topic, events}`): a string-keyed map with a binary `"type"` and a map
  `"payload"` (absent is `%{}`). A payload that arrives as JSON text is decoded. Anything else is
  an `{:error, reason}`, so one bad row cannot crash the process that folds the batch.
  """
  require Logger
  alias Polianka.Boundary.{Events, Parse}

  @enforce_keys [:type, :payload, :v, :extra]
  defstruct [:type, :payload, :v, :extra]

  @type t :: %__MODULE__{type: String.t(), payload: map() | struct(), v: non_neg_integer() | nil, extra: map()}
  @type raw :: %{required(String.t()) => term()}

  @doc """
  The event as a struct: `payload` upcast to the current version and, for the types in
  `Polianka.Boundary.Events`, a struct of its own. Keys other than type, payload and v go to `extra`.
  A parse error is counted under `parse_error:event:<key>`.
  """
  @spec parse(term()) :: {:ok, t()} | {:error, term()}
  def parse(raw) do
    Parse.check(:event, raw, fn raw ->
      with {:ok, ev} <- parse_event(raw),
           v = version(ev["v"]),
           {:ok, payload} <- Events.build(ev["type"], upcast(ev["type"], v, ev["payload"])) do
        {:ok, %__MODULE__{type: ev["type"], payload: payload, v: v, extra: Map.drop(ev, ["type", "payload", "v"])}}
      end
    end)
  end

  @doc "Bring a payload written at version `v` to the current one (one step per version, see `Polianka.Protocol.Upcast`)."
  @spec upcast(String.t(), non_neg_integer() | nil, map()) :: map()
  def upcast(type, v, payload), do: Polianka.Protocol.Upcast.upcast(type, payload, v)

  defp version(v) when is_integer(v) and v >= 0, do: v
  defp version(_), do: nil

  @spec parse_event(term()) :: {:ok, raw()} | {:error, term()}
  def parse_event(%{} = ev) when not is_struct(ev) do
    ev = stringify(ev)

    with {:ok, type} <- type(ev["type"]),
         {:ok, payload} <- payload(ev["payload"]) do
      {:ok, ev |> Map.put("type", type) |> Map.put("payload", payload)}
    end
  end

  def parse_event(_), do: {:error, :not_a_map}

  @doc "Every readable event of a batch, in order. Unreadable ones are dropped and logged once."
  @spec parse_events(term()) :: [t()]
  def parse_events(evs) when is_list(evs) do
    {ok, bad} =
      Enum.reduce(evs, {[], []}, fn e, {ok, bad} ->
        case parse_event(e) do
          {:ok, ev} ->
            # shadow: the struct parser counts what it would refuse; the raw map is still what callers get
            if match?({:error, _}, parse(ev)) and Parse.strict?(:event), do: {ok, [:strict | bad]}, else: {[ev | ok], bad}
          {:error, r} -> {ok, [r | bad]}
        end
      end)

    if bad != [], do: Polianka.Counters.fallback(:boundary_event_dropped, Enum.uniq(bad))
    if bad != [], do: Logger.warning("dropped #{length(bad)} unreadable event(s): #{inspect(Enum.uniq(bad))}")
    Enum.reverse(ok)
  end

  def parse_events(_), do: []

  defp type(t) when is_binary(t) and t != "", do: {:ok, t}
  defp type(_), do: {:error, :bad_type}

  defp payload(nil), do: {:ok, %{}}
  defp payload(%{} = p) when not is_struct(p), do: {:ok, p}

  defp payload(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, %{} = p} -> {:ok, p}
      _ -> {:error, :bad_payload}
    end
  end

  defp payload(_), do: {:error, :bad_payload}

  defp stringify(m), do: Parse.stringify(m)
end
