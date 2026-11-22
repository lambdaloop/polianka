defmodule PoliankaWeb.SessionModels do
  @moduledoc """
  Per-mode model defaults for new sessions (TS session_models.py, D46): a global map and per-topic
  overrides, each `%{mode => %{"model" => str | nil, "thinking" => str | nil}}`. `effective/1` is the
  topic field over the global field; spawns without an explicit model use it.
  """
  alias PoliankaWeb.HubSettings

  @modes ~w(research ops build studio)
  @thinking ~w(off minimal low medium high xhigh)
  def modes, do: @modes
  def thinking_levels, do: @thinking

  defp key(nil), do: "session_models"
  defp key(tid), do: "session_models:topic:" <> tid

  @spec get(String.t() | nil) :: map
  def get(tid \\ nil) do
    case HubSettings.get(key(tid), %{}) do
      %{} = m -> Map.take(m, @modes) |> Map.filter(fn {_, v} -> is_map(v) end)
      _ -> %{}
    end
  end

  def effective(tid) do
    g = get(nil)
    p = if tid, do: get(tid), else: %{}

    for m <- @modes, reduce: %{} do
      acc ->
        model = get_in(p, [m, "model"]) || get_in(g, [m, "model"])
        thinking = get_in(p, [m, "thinking"]) || get_in(g, [m, "thinking"])
        if model || thinking, do: Map.put(acc, m, %{"model" => model, "thinking" => thinking}), else: acc
    end
  end

  @doc "Default model/thinking for a new session of `mode` in `tid`: `{model | nil, thinking | nil}`."
  def default_for(tid, mode) do
    e = Map.get(effective(tid), to_string(mode), %{})
    {e["model"], e["thinking"]}
  end

  @doc "Parse `model_<mode>` / `thinking_<mode>` form fields → `{:ok, map}` | `{:error, msg}`."
  def parse_form(params) do
    Enum.reduce_while(@modes, {:ok, %{}}, fn m, {:ok, acc} ->
      model = String.trim(to_string(params["model_" <> m] || ""))
      thinking = String.trim(to_string(params["thinking_" <> m] || ""))

      cond do
        String.length(model) > 120 or String.match?(model, ~r/\s/) ->
          {:halt, {:error, "#{m}: model must be one name like haiku or provider/model-id"}}

        thinking != "" and thinking not in @thinking ->
          {:halt, {:error, "#{m}: thinking must be one of #{Enum.join(@thinking, ", ")}"}}

        model != "" or thinking != "" ->
          {:cont, {:ok, Map.put(acc, m, %{"model" => blank(model), "thinking" => blank(thinking)})}}

        true ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  def put(tid, map) when is_map(map) do
    HubSettings.put(key(tid), if(map == %{}, do: nil, else: map))
    :ok
  end

  defp blank(""), do: nil
  defp blank(s), do: s
end
