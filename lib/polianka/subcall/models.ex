defmodule Polianka.Subcall.Models do
  @moduledoc """
  The hub's sub-call model catalog and credentials (stands in for pi's `modelRegistry`).

  A model is available when its provider has an API key. Keys come from
  `config :polianka, :subcall, api_keys: %{"anthropic" => …, "openai" => …}` or the environment
  (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`). `base_urls` overrides the endpoints (an OpenAI-compatible
  gateway, a test server). `models` replaces the catalog below; `triage_model` ("provider/id") pins
  the model sub-calls use, else the cheapest available one is picked.

  Prices are $ per million tokens (list prices, for cost accounting only).
  """

  @env %{"anthropic" => "ANTHROPIC_API_KEY", "openai" => "OPENAI_API_KEY"}
  @base %{"anthropic" => "https://api.anthropic.com", "openai" => "https://api.openai.com"}

  defp cfg, do: Polianka.Config.get(:subcall)

  def catalog,
    do:
      Keyword.get_lazy(cfg(), :models, fn ->
        Enum.map(Polianka.Config.get(:model_catalog), &Map.put(&1, :cost, catalog_cost(&1.provider, &1.id)))
      end)

  @doc """
  The model thread titles, descriptions and thinking summaries run on (config key `thread_model`): that id from
  `models` when listed, else any Anthropic model re-labelled with the catalog price of the id, else the cheapest.
  """
  def thread_model(models) do
    id = Polianka.Config.get(:thread_model)

    case Enum.find(models, &(&1.id == id)) || Enum.find(models, &(&1.provider == "anthropic")) do
      nil -> Polianka.Subcall.pick_triage_model(models, nil)
      %{id: ^id} = m -> m
      m -> %{m | id: id} |> Map.put(:cost, catalog_cost(m.provider, id))
    end
  end

  # $ per million tokens from the one price table; Anthropic cache writes cost 1.25x input, OpenAI has none
  defp catalog_cost(provider, id) do
    case Map.get(Polianka.Config.get(:model_prices), id) do
      [i, o, r] ->
        write = if provider == "anthropic", do: i * 1.25, else: 0.0
        %{input: i / 1, output: o / 1, cache_read: r / 1, cache_write: write}

      _ ->
        %{}
    end
  end

  @doc """
  Models whose provider has credentials. With no Anthropic key, the Anthropic models run through
  jcode's own Claude login (`via: :jcode`, `Polianka.Subcall.Jcode`) when one is present
  (`config :polianka, :subcall, jcode: false` turns that off).
  """
  def available do
    keyed = Enum.filter(catalog(), &(api_key(&1.provider) != nil))

    via_jcode =
      if api_key("anthropic") == nil and Keyword.get(cfg(), :jcode, true) and Polianka.Subcall.Jcode.available?() do
        for m <- catalog(), m.provider == "anthropic", do: Map.put(m, :via, :jcode)
      else
        []
      end

    keyed ++ via_jcode
  end

  def api_key(provider) do
    case Map.get(Keyword.get(cfg(), :api_keys, %{}), provider) do
      k when is_binary(k) and k != "" ->
        k

      _ ->
        case @env[provider] && System.get_env(@env[provider]) do
          k when is_binary(k) and k != "" -> k
          _ -> nil
        end
    end
  end

  def base_url(provider), do: Map.get(Keyword.get(cfg(), :base_urls, %{}), provider) || @base[provider]

  @doc "The configured triage model, else the cheapest available one (nil when none has credentials)."
  def triage_model, do: Polianka.Subcall.pick_triage_model(available(), nil, Keyword.get(cfg(), :triage_model))
end
