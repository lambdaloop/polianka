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

  @catalog [
    %{provider: "anthropic", id: "claude-haiku-5-5", cost: %{input: 0.1, output: 0.5, cache_read: 0.01, cache_write: 0.125}},
    %{provider: "openai", id: "gpt-5-mini", cost: %{input: 0.25, output: 2.0, cache_read: 0.025, cache_write: 0.0}}
  ]

  @env %{"anthropic" => "ANTHROPIC_API_KEY", "openai" => "OPENAI_API_KEY"}
  @base %{"anthropic" => "https://api.anthropic.com", "openai" => "https://api.openai.com"}

  defp cfg, do: Application.get_env(:polianka, :subcall, [])

  def catalog, do: Keyword.get(cfg(), :models, @catalog)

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
      k when is_binary(k) and k != "" -> k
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
