defmodule Polianka.Jcode.Effort do
  @moduledoc """
  The reasoning effort a pick is checked against before it is sent, and the config default used by sub-calls.
  A session's level is what jcode reports (settings events); nothing here plans or replaces one.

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

  @doc "The config default level for a model's family (sub-call runner only); never low, never off on always-on models."
  def planned(model) do
    level =
      case family(model) do
        nil -> @fallback
        fam -> Map.get(table(), fam, @fallback)
      end

    if level == "off" and always_on?(model), do: @fallback, else: level
  end

  @doc """
  Whether a level can be sent for a model: `:ok`, or `{:error, reason}`. Nothing is replaced: a level that cannot be
  sent is not sent, and jcode keeps the level it runs (reason :invalid for nil, blank, swarm, none or an unknown
  level; :off_always_on where thinking is always on; :off_unknown_model for off outside Opus, Sonnet and Haiku 5.5).
  """
  def check(level, model) do
    cond do
      level not in @levels -> {:error, :invalid}
      level == "off" and always_on?(model) -> {:error, :off_always_on}
      level == "off" and family(model) == nil -> {:error, :off_unknown_model}
      true -> :ok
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
