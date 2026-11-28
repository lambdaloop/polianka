defmodule Polianka.Tools.Hub.SpawnPlanTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub.SpawnPlan

  test "root caller defaults to research with its template access" do
    assert {:ok, %{mode: "research", role: role, access: acc}} = SpawnPlan.resolve(%{}, nil, "agent")
    assert is_binary(role)
    assert is_list(acc["write"])
  end

  test "a child does not inherit the caller's kind: no settings means read, solo, no plan" do
    assert {:ok, %{mode: "research", settings: %{"access" => ["read"]}}} = SpawnPlan.resolve(%{}, "ops", "agent")
  end

  test "an unknown preset is an error that points at the three settings" do
    assert {:error, "preset: unknown" <> _} = SpawnPlan.resolve(%{"mode" => "bogus"}, nil, "agent")
  end

  test "agent may not spawn treevee, human may" do
    assert {:error, "kind_not_allowed" <> _} = SpawnPlan.resolve(%{"mode" => "treevee"}, nil, "agent")
    assert {:error, "kind_not_allowed" <> _} = SpawnPlan.resolve(%{"mode" => "build"}, "research", "agent")
    assert {:ok, %{mode: "build", role: "worker"}} = SpawnPlan.resolve(%{"mode" => "build"}, "build", "agent")
  end

  test "build child writes dev/specs" do
    {:ok, %{access: a}} =
      SpawnPlan.resolve(%{"mode" => "build", "access" => %{"write" => ["src/**"]}}, "build", "agent")

    assert "dev/specs/**" in a["write"]
  end

  test "access validation lists all errors" do
    assert {:error, msg} =
             SpawnPlan.access(%{"network" => "maybe", "data_write" => ["rel"], "cwd" => "/abs"}, "research", nil)

    assert msg =~ "network"
    assert msg =~ "data_write"
    assert msg =~ "cwd"
  end

  test "access normalizes json string, hub alias, write_notes filtered" do
    raw = ~s({"write":["a/**"],"network":"hub","commit":"true","write_notes":{"a/**":" x ","b":"y"}})
    {:ok, a} = SpawnPlan.access(raw, "research", nil)
    assert a["write"] == ["a/**"]
    assert a["network"] == "hub-only"
    assert a["commit"] == true
    assert a["write_notes"] == %{"a/**" => "x"}
    assert {:error, _} = SpawnPlan.access("[1]", "research", nil)
  end
end
