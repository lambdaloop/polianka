defmodule Polianka.Prompts.EvalCasesTest do
  @moduledoc "c12 (lane K): eval cases load, name real rules, and the prompt they run against says what they test."
  use ExUnit.Case, async: true

  alias Polianka.Root.PromptEvals

  @root Path.join(__DIR__, "..") |> Path.expand()
  @shipped Path.join([@root, "..", "priv", "prompts"]) |> Path.expand()
  @evals Path.join(__DIR__, "evals")
  @state Path.join([@root, "root", "fixtures", "input_compose.json"])
         |> File.read!()
         |> JSON.decode!()
         |> Map.fetch!("compose_cases")
         |> hd()
         |> Map.fetch!("state")

  setup do
    %{lib: PromptEvals.library(@shipped), cases: PromptEvals.load(@evals)}
  end

  # K6 (an ask's deadline falls back to a recorded assumption) is retired: asks happen only at the start
  test "one case per research incident and per rule K1-K5", %{cases: cases} do
    assert Enum.count(cases, &Map.has_key?(&1, "incident")) >= 4
    assert ~w(K1 K2 K3 K4 K5) -- Enum.map(cases, & &1["rule"]) == []
    assert cases |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == length(cases)
  end

  test "every case is valid against the shipped prompts", %{cases: cases, lib: lib} do
    for c <- cases, do: assert(PromptEvals.problems(c, lib) == [], c["id"])
  end

  test "the composed prompt of each case has its rule's text", %{cases: cases} do
    for c <- cases do
      assert PromptEvals.prompt_misses(c, PromptEvals.prompt(c, @state, "s_r1", @shipped)) == [], c["id"]
    end
  end

  test "grade checks required and forbidden patterns on a reply" do
    c = %{"required" => ["hub_watch"], "forbidden" => ["tail\\s+-f"]}
    assert PromptEvals.grade(c, "I call hub_watch with lsf_job") == []
    assert PromptEvals.grade(c, "tail -f the log") == ["missing /hub_watch/", "forbidden /tail\\s+-f/"]
  end
end
