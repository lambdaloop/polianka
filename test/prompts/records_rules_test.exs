defmodule Polianka.Prompts.RecordsRulesTest do
  @moduledoc "c12 (lane K): the prompt rules fragments; every records kind is new, so each rule renders its new text."
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Root.{PromptCompose, PromptRules, PromptsRt}

  @root Path.join(__DIR__, "..") |> Path.expand()
  @shipped Path.join([@root, "..", "priv", "prompts"]) |> Path.expand()
  @golden Path.join([__DIR__, "fixtures", "all_new"])
  @state Path.join([@root, "root", "fixtures", "input_compose.json"])
         |> File.read!()
         |> JSON.decode!()
         |> Map.fetch!("compose_cases")
         |> hd()
         |> Map.fetch!("state")

  @settings %{"access" => ["read", "jobs"], "pace" => "tending", "plan" => "off"}

  setup do
    %{lib: PromptCompose.load_library(shipped_dir: @shipped, repo: nil)}
  end

  # a child with jobs access and tending pace, so every fragment's parent layer is in its prompt
  defp state do
    kids =
      Enum.map(@state["children"], fn c ->
        if c["id"] == "s_r1",
          do: Map.merge(c, %{"mode" => "research", "settings" => @settings, "access" => %{"jobs" => true}}),
          else: c
      end)

    @state |> Map.put("folder", false) |> Map.put("children", kids)
  end

  defp compose(sid \\ "s_r1", st \\ state()) do
    {:ok, text, c} = Prompts.compose(st, sid, prompts_dir: @shipped, read_task: fn _ -> nil end)
    {text, c.record}
  end

  defp text(lib, name), do: String.trim_trailing(PromptRules.fragments(lib)[name].body)

  test "every fragment has a rule id and a summary", %{lib: lib} do
    frags = PromptRules.fragments(lib)
    assert map_size(frags) == 11

    for {name, f} <- frags do
      assert f.meta["rule"] in ~w(K1 K2 K3 K4 K5 K6), name
      assert is_binary(f.meta["summary"]), name
    end
  end

  test "each fragment is used exactly once across the shipped prompt files", %{lib: lib} do
    bodies = lib.shipped |> Enum.reject(fn {id, _} -> PromptRules.fragment_id?(id) end) |> Enum.map(&elem(&1, 1).body)

    for name <- Map.keys(PromptRules.fragments(lib)) do
      n = bodies |> Enum.map(&length(String.split(&1, "{{rule_#{name}}}"))) |> Enum.map(&(&1 - 1)) |> Enum.sum()
      assert n == 1, name
    end
  end

  test "the prompt carries every rule's new text and no record_modes", %{lib: lib} do
    {text, rec} = compose()
    refute text =~ "{{"
    refute Map.has_key?(rec, :record_modes)

    for name <- Map.keys(PromptRules.fragments(lib)) do
      assert text =~ text(lib, name), name
    end

    assert text =~ "on approval the access applies at your next tool call, without a restart"
    refute text =~ "on approval your session restarts with the access within seconds"
    refute text =~ "If she hasn't answered in 10 min"
  end

  test "every prompt is byte-identical to the all-new output before the switch was retired" do
    for sid <- [@state["root_sid"] | Enum.map(@state["children"], & &1["id"])] do
      {text, _} = compose(sid)
      assert text == File.read!(Path.join(@golden, "#{sid}.txt")), sid
    end

    assert PromptsRt.dynamic_for(state(), @state["root_sid"]) == File.read!(Path.join(@golden, "dynamic.txt"))
  end

  test "a stale record_modes key in the input changes nothing" do
    {text, _} = compose()
    old = Map.new(~w(grant watch ask_answer), &{&1, "old"})
    assert {^text, _} = compose("s_r1", Map.put(state(), "record_modes", old))

    assert PromptsRt.dynamic_for(Map.put(state(), "record_modes", old), "s_root") =~
             "Every ask waits until its deadline"
  end

  test "the checking-your-own-work section is in every prompt" do
    {text, _} = compose()
    assert text =~ "## Checking your own work"
    assert text =~ "A first-try success gets one more check"
  end

  test "a library without fragments gives no rule vars" do
    lib = PromptCompose.library_from(%{"base" => "---\nid: base\nversion: 1\n---\nhi"})
    assert PromptRules.vars(lib, %{}) == %{}
  end
end
