defmodule Polianka.Harness.Jcode.HomeFilesTest do
  use ExUnit.Case, async: true
  alias Polianka.Harness.Jcode.HomeFiles

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-homefiles-#{System.unique_integer([:positive])}")
    from = Path.join(dir, "manager")
    to = Path.join(dir, "child")
    File.mkdir_p!(from)
    File.mkdir_p!(to)
    on_exit(fn -> File.rm_rf(dir) end)
    %{from: from, to: to}
  end

  test "a child home links the manager's mcp.json, so jcode finds the MCP servers", %{from: from, to: to} do
    mcp = Path.join(from, "mcp.json")
    File.write!(mcp, ~s({"mcpServers":{"scholar-openalex":{"command":"python3","args":[]}}}))

    assert :ok = HomeFiles.seed_home(from, to)
    assert File.read_link!(Path.join(to, "mcp.json")) == mcp
    assert File.read!(Path.join(to, "mcp.json")) =~ "scholar-openalex"
  end

  test "a child home with its own mcp.json keeps it", %{from: from, to: to} do
    File.write!(Path.join(from, "mcp.json"), "{}")
    File.write!(Path.join(to, "mcp.json"), ~s({"servers":{}}))

    assert :ok = HomeFiles.seed_home(from, to)
    refute match?({:ok, _}, File.read_link(Path.join(to, "mcp.json")))
    assert File.read!(Path.join(to, "mcp.json")) == ~s({"servers":{}})
  end

  test "no manager mcp.json means nothing is seeded", %{from: from, to: to} do
    assert :ok = HomeFiles.seed_home(from, to)
    refute File.exists?(Path.join(to, "mcp.json"))
  end
end
