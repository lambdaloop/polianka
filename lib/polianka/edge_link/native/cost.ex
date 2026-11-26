defmodule Polianka.EdgeLink.Native.Cost do
  @moduledoc """
  Running cost of one jcode session from its `token_usage` frames (port of TS host/jcode-cost.ts):
  list prices (jcode's pricing.rs) times a per-provider multiplier (anthropic 0.1). Counts identical
  to the previous frame are jcode's end-of-stream repeat (skipped); the same prompt with more output
  is the same call growing (only the difference counts); an unpriced model is counted as unpriced
  tokens, never as $0.
  """
  defstruct total: 0.0, by_model: %{}, unpriced: %{}, tokens: 0, last: nil

  @type t :: %__MODULE__{total: float(), by_model: map(), unpriced: map(), tokens: non_neg_integer(), last: term()}

  @multipliers %{"anthropic" => 0.1}

  def new, do: %__MODULE__{}

  @doc "List price `{input, output, cache_read}` USD per million tokens, or nil."
  def price(provider, model) do
    id = String.replace(to_string(model || ""), ~r/\[1m\]$/, "")
    known = provider in ["anthropic", "openai"] or String.starts_with?(id, "claude-") or String.starts_with?(id, "gpt-")

    with true <- known, [i, o, r] <- Map.get(Polianka.Config.get(:model_prices), id) do
      {i, o, r}
    else
      _ -> nil
    end
  end

  def multiplier(provider, cfg \\ nil) do
    case cfg && cfg[provider] do
      v when is_number(v) and v >= 0 -> v
      _ -> Map.get(@multipliers, provider, 1)
    end
  end

  @doc "USD cost of one call's tokens (multiplier applied), or nil when unpriced."
  def call_cost(provider, model, t, opts \\ []) do
    case price(provider, model) do
      nil ->
        nil

      {pi, po, pc} ->
        anthropic = provider == "anthropic" or String.starts_with?(to_string(model), "claude-")
        split = anthropic or t.cache_write > 0 or t.cache_read > t.input
        fresh = if split, do: t.input, else: max(0, t.input - t.cache_read - t.cache_write)
        write = if anthropic and opts[:cache_ttl_1h], do: 2, else: 1.25
        k = Keyword.get(opts, :multiplier, multiplier(provider)) / 1.0e6
        fresh * pi * k + t.output * po * k + t.cache_read * pc * k + t.cache_write * pi * write * k
    end
  end

  @doc "Account one `token_usage` frame priced as `provider/model`."
  def observe(%__MODULE__{} = c, f, provider, model, opts \\ []) do
    n = fn k ->
      case f[k] do
        v when is_number(v) -> v
        _ -> 0
      end
    end

    t = %{
      input: n.("input"),
      output: n.("output"),
      cache_read: n.("cache_read_input"),
      cache_write: n.("cache_creation_input")
    }

    provider = provider || provider_of(model)
    key = "#{provider}/#{model}"
    l = c.last

    same =
      l != nil and l.key == key and l.input == t.input and l.cache_read == t.cache_read and
        l.cache_write == t.cache_write and t.output >= l.output

    if same and t.output == l.output do
      c
    else
      usage = call_cost(provider, model, t, opts)
      all = t.input + t.output + t.cache_read + t.cache_write
      ntok = if same, do: t.output - l.output, else: all
      delta = if (same and usage) && l.usage, do: usage - l.usage, else: usage
      c = %{c | last: Map.merge(t, %{key: key, usage: usage}), tokens: c.tokens + ntok}

      if delta == nil,
        do: %{c | unpriced: Map.update(c.unpriced, key, ntok, &(&1 + ntok))},
        else: %{c | total: c.total + delta, by_model: Map.update(c.by_model, key, delta, &(&1 + delta))}
    end
  end

  defp provider_of(model) do
    m = to_string(model)

    cond do
      String.starts_with?(m, "claude-") -> "anthropic"
      String.starts_with?(m, "gpt-") -> "openai"
      true -> "unknown"
    end
  end

  @doc "session.status cost fields; `cost_usd` only when something was priced or nothing was spent (unknown is not $0)."
  def stats(%__MODULE__{} = c) do
    base = %{"cost_by_model" => Map.new(c.by_model, fn {k, v} -> {k, r6(v)} end), "tokens" => c.tokens}
    if c.total > 0 or c.unpriced == %{}, do: Map.put(base, "cost_usd", r6(c.total)), else: base
  end

  def r6(x), do: Float.round(x / 1, 6)
end
