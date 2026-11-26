defmodule PoliankaWeb.ThinkSumTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive.ThinkSum

  @m %{provider: "anthropic", id: "claude-haiku-5-5", cost: %{input: 0.1, output: 0.5}}

  defp transport(answers) do
    {:ok, ag} = Agent.start_link(fn -> answers end)

    fn _m, ctx, _o ->
      send(self(), {:ctx, ctx})

      a =
        Agent.get_and_update(ag, fn
          [h | t] -> {h, t}
          [] -> {"", []}
        end)

      {:ok, %{text: a, usage: %{input: 10, output: 5}, stop_reason: "end_turn"}}
    end
  end

  test "one line from the model, block wrapped as untrusted" do
    deps = [models: [@m], transport: transport(["Date column probably parsed as string\n"])]
    assert ThinkSum.summarize("I think the date column is a string.", deps) == "Date column probably parsed as string"
  end

  test "retries when over 80 chars, then cuts at a word with …" do
    long = String.duplicate("word ", 30)
    deps = [models: [@m], transport: transport([long, long, "Short enough line"])]
    assert ThinkSum.summarize("x", deps) == "Short enough line"

    deps = [models: [@m], transport: transport([long, long, long])]
    l = ThinkSum.summarize("x", deps)
    assert String.length(l) <= 80 and String.ends_with?(l, "…") and not String.contains?(l, "wor…")
  end

  test "no model: nil, and the row falls back to the first sentence" do
    assert ThinkSum.summarize("x", models: []) == nil
    assert ThinkSum.first_sentence("Revert 892199e first. Then rerun tests.") == "Revert 892199e first"
    assert ThinkSum.shown("Plan:   drop Logger,\nthen rerun") == "Plan: drop Logger, then rerun"
    assert String.length(ThinkSum.first_sentence(String.duplicate("abc ", 50))) <= 80
  end

  test "disabled in tests: ensure starts nothing" do
    assert ThinkSum.ensure("some block", "k") == :ok
    refute_receive {:think_sum, _, _}, 50
  end
end
