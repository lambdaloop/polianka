defmodule Polianka.Jcode.Effort do
  @moduledoc """
  The reasoning effort a session plans, sends and keeps: one table for every
  path that sends effort (spawn, switch, restart replay, swarm helpers).

  Low is never a default. It reaches the wire only from an explicit pick.
  The table is overridable with `config :polianka, effort_defaults: %{"haiku-5.5" => "high"}`.
  Models whose thinking is always on (jcode `anthropic_thinking_always_on`) cannot take `off`.
  """

  alias Polianka.Jcode.Catalog

  @levels ~w(off minimal low medium high xhigh max)
  @table %{"opus-5.5" => "medium", "sonnet-5.5" => "high", "haiku-5.5" => "xhigh"}
  @fallback "xhigh"
  @family ~r/^claude-(opus|sonnet|haiku)-5[-.]5(?!\d)/
  @always_on ~r/^claude-(opus-5[-.]5|fable-5[-.][12])(?!\d)/

  @doc "Levels Lili can pick (polianka names)."
  def levels, do: @levels

  @doc "Per-family planned levels: the shipped table with any `:effort_defaults` override."
  def table do
    overrides =
      for {k, v} <- Application.get_env(:polianka, :effort_defaults, %{}),
          to_string(v) in @levels,
          into: %{},
          do: {to_string(k), to_string(v)}

    Map.merge(@table, overrides)
  end

  @doc "Family key such as \"haiku-5.5\" for a Claude 5.5 model, else nil."
  def family(model) do
    case Regex.run(@family, base(model)) do
      [_, fam] -> fam <> "-5.5"
      _ -> nil
    end
  end

  @doc "Thinking that cannot be turned off on this model (jcode anthropic_thinking_always_on)."
  def always_on?(model), do: Regex.match?(@always_on, base(model))

  @doc "The level planned for a model from the table (never low, never off on always-on models)."
  def planned(model) do
    level =
      case family(model) do
        nil -> @fallback
        fam -> Map.get(table(), fam, @fallback)
      end

    if level == "off" and always_on?(model), do: @fallback, else: level
  end

  @doc """
  The level a stored value sends for a model: `{level, nil}` keeps it, `{planned, reason}`
  replaces it (reason :missing, :invalid for swarm, none or unknown, :off_always_on, or
  :off_unknown_model: off is kept only for a known table family (Opus, Sonnet, Haiku 5.5);
  for a blank or unknown model, off may be an always-on model's, and jcode runs it as low).
  """
  def resolve(stored, model) do
    cond do
      stored in [nil, ""] -> {planned(model), :missing}
      stored not in @levels -> {planned(model), :invalid}
      stored == "off" and always_on?(model) -> {planned(model), :off_always_on}
      stored == "off" and family(model) == nil -> {planned(model), :off_unknown_model}
      true -> {stored, nil}
    end
  end

  @doc "The jcode reasoning effort sent on the wire for a level."
  def wire("minimal"), do: "low"
  def wire(level), do: Catalog.effort(level)

  defp base(model) do
    model
    |> to_string()
    |> String.split(["/", ":"])
    |> List.last()
    |> String.downcase()
  end
end
