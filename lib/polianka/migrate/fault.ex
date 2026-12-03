defmodule Polianka.Migrate.Fault do
  @moduledoc """
  Fault injection for the window rehearsal (B7): config `migration_fault` is `point=action,point=action`.
  Points are `before:<phase>`, `after:<phase>` and `topic:<phase>:<topic id>`; actions are `exit` (the run
  ends with `exit(:fault)`), `fail` (`hit/1` returns an error the phase turns into an abort), `raise` and
  `hang` (wait in 100 ms steps until the config is cleared). Nothing happens when the key is blank or
  `migration_window_enabled` is off, so a stray env var on the live node is harmless.
  """
  alias Polianka.Config

  @doc "Run the configured action for `point`, `:ok` when none is set."
  def hit(point) do
    case action(point) do
      nil -> :ok
      "exit" -> exit(:fault)
      "raise" -> raise "migration fault at #{point}"
      "hang" -> hang(point)
      _ -> {:error, {:fault, point}}
    end
  end

  @doc "The action configured for `point`, or nil."
  def action(point) do
    if Config.get(:migration_window_enabled) == true, do: Map.get(parse(Config.get(:migration_fault)), point)
  end

  @doc "`\"a=exit,b=fail\"` as a map."
  def parse(text) when is_binary(text) do
    for pair <- String.split(text, ",", trim: true),
        [point, act] <- [String.split(pair, "=", parts: 2)],
        into: %{},
        do: {String.trim(point), String.trim(act)}
  end

  def parse(_), do: %{}

  defp hang(point) do
    receive do
    after
      100 -> if action(point) == "hang", do: hang(point), else: :ok
    end
  end
end
