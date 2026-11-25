defmodule Polianka.Boundary.Event do
  @moduledoc """
  Boundary parser for committed events as the topic process hands them to consumers
  (`{:appended, topic, events}`): a string-keyed map with a binary `"type"` and a map
  `"payload"` (absent is `%{}`). A payload that arrives as JSON text is decoded. Anything else is
  an `{:error, reason}`, so one bad row cannot crash the process that folds the batch.
  """
  require Logger

  @type t :: %{required(String.t()) => term()}

  @spec parse_event(term()) :: {:ok, t()} | {:error, term()}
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
          {:ok, ev} -> {[ev | ok], bad}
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

  defp stringify(m), do: Map.new(m, fn {k, v} -> {if(is_atom(k), do: Atom.to_string(k), else: k), v} end)
end
