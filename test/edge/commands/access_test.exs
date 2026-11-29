defmodule Polianka.Edge.Commands.AccessTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Commands.Access

  test "grant create needs a class and stamps the actor" do
    assert {:error, "grant: d12_class required"} = Access.grant_plan(%{"args" => %{"op" => "create"}}, "s")

    {:create, at} =
      Access.grant_plan(
        %{"topic" => "t", "args" => %{"op" => "create", "class" => "net", "scope" => %{"h" => 1}, "note" => "n"}},
        "s1"
      )

    assert %{"class" => "net", "topic" => "t", "session" => "s1", "by" => "human", "via" => "web", "allows" => "n"} = at
    refute Map.has_key?(at, "expires_at")
    {:create, at} = Access.grant_plan(%{"actor" => "manager", "op" => "create", "class" => "x"}, nil)
    assert at["by"] == "manager"
  end

  test "grant revoke and unknown op" do
    assert {:revoke, "g1"} = Access.grant_plan(%{"args" => %{"op" => "revoke", "policy" => "g1"}}, "s")
    assert {:error, "grant: policy id required"} = Access.grant_plan(%{"args" => %{"op" => "revoke"}}, "s")
    assert {:error, "grant: unknown op nil"} = Access.grant_plan(%{}, "s")
  end

  test "auto_add adds the write entry with its note" do
    next = Access.auto_add_next(%{"write" => ["/a"]}, "/b", "why")
    assert "/b" in next["write"] and "/a" in next["write"]
    assert next["write_notes"]["/b"] == "why"
  end

  test "auto_add text" do
    assert Access.auto_add_text("/b", "why", false) == "Added /b to your writes (why)."
    assert Access.auto_add_text("/b", "why", true) =~ "at a tool-call boundary or when your turn ends"
  end
end
