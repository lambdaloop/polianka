defmodule Polianka.Tools.Hub.SpawnPlanSettingsTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub.SpawnPlan

  test "with no settings the plan is read, solo, no plan; the old mode arg is a preset shortcut" do
    assert {:ok, %{mode: "research", settings: %{"access" => ["read"], "pace" => "solo", "plan" => "off"}}} =
             SpawnPlan.resolve(%{}, nil, "human")

    assert {:ok, %{mode: "build", settings: %{"access" => ["code"], "pace" => "solo", "plan" => "first"}}} =
             SpawnPlan.resolve(%{"mode" => "build"}, nil, "human")
  end

  test "access, pace and plan are enough without a preset" do
    a = %{"access" => ["code", "jobs"], "pace" => "tending", "plan" => "off"}

    assert {:ok, %{settings: s, access: acc, family: "build"}} = SpawnPlan.resolve(a, nil, "human")
    assert s == %{"access" => ["code", "jobs"], "pace" => "tending", "plan" => "off"}
    assert acc["commit"] == true and acc["jobs"] == true
    assert {:error, e} = SpawnPlan.resolve(%{"access" => ["read"], "plan" => "first"}, nil, "human")
    assert e =~ "plan first needs code"
  end

  test "a preset stands in for the mode and carries its three settings" do
    assert {:ok, %{mode: "ops", settings: s}} = SpawnPlan.resolve(%{"preset" => "ops"}, nil, "human")
    assert s == %{"access" => ["jobs", "data"], "pace" => "tending", "plan" => "off"}
  end

  test "single settings override the preset, and code access turns on commit" do
    a = %{"preset" => "research", "pace" => "together", "plan" => "first", "access_tags" => ["code"]}
    assert {:ok, %{settings: s, access: acc}} = SpawnPlan.resolve(a, nil, "human")
    assert s == %{"access" => ["code"], "pace" => "together", "plan" => "first"}
    assert acc["commit"] == true
  end

  test "bad values are refused before anything is written" do
    assert {:error, e} = SpawnPlan.resolve(%{"preset" => "build", "pace" => "fast"}, nil, "human")
    assert e =~ "pace"
    assert {:error, e} = SpawnPlan.resolve(%{"preset" => "build", "access_tags" => ["root"]}, nil, "human")
    assert e =~ "access"
    assert {:error, e} = SpawnPlan.resolve(%{"preset" => "nope"}, nil, "human")
    assert e =~ "give access, pace and plan"
  end

  test "who may start which kind is unchanged: an agent cannot start a build from a research session" do
    assert {:error, "kind_not_allowed" <> _} = SpawnPlan.resolve(%{"preset" => "build"}, "research", "agent")
  end
end
