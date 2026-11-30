defmodule Polianka.Jcode.Effort do
  @moduledoc """
  The reasoning effort a session plans, sends and keeps: one table for every
  path that sends effort (spawn, switch, restart replay, swarm helpers).

  Low is never a default. It reaches the wire only from an explicit pick.
  The shipped table is the default of config key `effort_defaults`; an override that names an unknown level falls back to it.
  Models whose thinking is always on (jcode `anthropic_thinking_always_on`) cannot take `off`.
  """

  alias Polianka.Jcode.Catalog

  @levels ~w(off minimal low medium high xhigh max)
  @fallback "xhigh"
  @family ~r/^(?:[a-z0-9.-]*anthropic\.)?claude-(opus|sonnet|haiku)-5[-.]5(?!\d)/
  @always_on ~r/^(?:[a-z0-9.-]*anthropic\.)?claude-(opus-5[-.]5|fable-5[-.][12])(?!\d)/

  @doc "Levels Lili can pick (polianka names)."
  def levels, do: @levels

  @doc "Per-family planned levels: the shipped table with any `:effort_defaults` override."
  def table do
    shipped = Polianka.Config.Schema.get(:effort_defaults).default

    overrides =
      for {k, v} <- Polianka.Config.get(:effort_defaults),
          to_string(v) in @levels,
          into: %{},
          do: {to_string(k), to_string(v)}

    Map.merge(shipped, overrides)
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

  @doc """
  The wire effort for a model whose caller named none: its family's planned level (config `effort_defaults`),
  never low. The jcode sub-call runner (`Polianka.Subcall.Jcode`) sets it as the run's reasoning effort, in place of
  jcode's own default.
  """
  def default(model), do: model |> planned() |> wire()

  @doc "The jcode reasoning effort sent on the wire for a level."
  def wire("minimal"), do: "low"
  def wire(level), do: Catalog.effort(level)

  @doc "The polianka level for a reasoning effort jcode reports (the reverse of wire: none is off)."
  def from_wire("none"), do: "off"
  def from_wire(effort), do: effort

  defp base(model) do
    model
    |> to_string()
    |> String.split(["/", ":"])
    |> List.last()
    |> String.downcase()
  end
end
