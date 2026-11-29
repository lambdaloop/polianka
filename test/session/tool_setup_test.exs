defmodule Polianka.Session.Server.ToolSetupTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server.ToolSetup

  @scholar ~w(scholar_search scholar_lookup scholar_citations scholar_references scholar_related scholar_fulltext)

  test "the manager's enabled tool list includes the six scholar tools" do
    enabled = ToolSetup.tools(%{}, "manager")["enabled"]

    for tool <- @scholar do
      assert tool in enabled, "#{tool} missing from the manager's enabled list"
    end
  end

  test "a child session's enabled tool list includes the six scholar tools" do
    enabled = ToolSetup.tools(%{}, nil)["enabled"]

    for tool <- @scholar do
      assert tool in enabled, "#{tool} missing from the child enabled list"
    end
  end

  test "an explicit policy enabled list replaces the default" do
    assert ToolSetup.tools(%{enabled: ["read"]}, "manager")["enabled"] == ["read"]
  end
end
