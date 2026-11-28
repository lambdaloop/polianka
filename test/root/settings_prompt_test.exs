defmodule Polianka.Root.SettingsPromptTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.Prompts

  @fixtures Path.join(__DIR__, "fixtures")
  @shipped Path.join([__DIR__, "..", "..", "priv", "prompts"]) |> Path.expand()
  @state @fixtures
         |> Path.join("input_compose.json")
         |> File.read!()
         |> JSON.decode!()
         |> Map.fetch!("compose_cases")
         |> hd()
         |> Map.fetch!("state")

  defp state(child_fields) do
    kids = Enum.map(@state["children"], fn c -> if c["id"] == "s_r1", do: Map.merge(c, child_fields), else: c end)
    @state |> Map.put("folder", false) |> Map.put("children", kids)
  end

  defp compose(st, sid \\ "s_r1") do
    {:ok, text, _} = Prompts.compose(st, sid, prompts_dir: @shipped, read_task: fn _ -> nil end)
    text
  end

  test "a session started before settings existed gets the blocks of its type's preset" do
    text = compose(state(%{"mode" => "research"}))
    assert text =~ "# Access: read"
    assert text =~ "# Pace: solo"
    assert text =~ "# Plan: off"
    refute text =~ "# Access: code"
    refute text =~ "# Pace: together"
  end

  test "stored settings choose the blocks, one per value" do
    st =
      state(%{
        "mode" => "research",
        "settings" => %{"access" => ["code", "jobs"], "pace" => "together", "plan" => "first"}
      })

    # code and jobs follow the declared access: give it
    st =
      update_in(st, ["children"], fn ks ->
        Enum.map(ks, &if(&1["id"] == "s_r1", do: Map.put(&1, "access", %{"commit" => true, "jobs" => true}), else: &1))
      end)

    text = compose(st)
    assert text =~ "# Access: code"
    assert text =~ "# Access: jobs"
    assert text =~ "# Pace: together"
    assert text =~ "# Plan: first"
    refute text =~ "# Pace: solo"
  end

  test "changing a setting changes the prompt of the next turn and nothing else" do
    a = compose(state(%{"mode" => "research"}))

    b =
      compose(
        state(%{"mode" => "research", "settings" => %{"access" => ["read"], "pace" => "together", "plan" => "off"}})
      )

    assert a =~ "# Pace: solo" and b =~ "# Pace: together"
    assert a =~ "# Plan: off" and b =~ "# Plan: off"
    assert a =~ "# Access: read" and b =~ "# Access: read"
  end

  test "blocks_text renders the new block of a changed setting for the change message" do
    st = state(%{"mode" => "research"})
    text = Prompts.blocks_text(st, "s_r1", ["settings/plan/first"], prompts_dir: @shipped)
    assert text =~ "# Plan: first"
  end
end
