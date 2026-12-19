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
    File.write!(mcp, ~s({"mcpServers":{"example-server":{"command":"python3","args":[]}}}))

    assert :ok = HomeFiles.seed_home(from, to)
    assert File.read_link!(Path.join(to, "mcp.json")) == mcp
    assert File.read!(Path.join(to, "mcp.json")) =~ "example-server"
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

  describe "provider profiles follow the user's config" do
    test "the copy takes the user's [providers.*] tables and keeps its own effort", %{from: user, to: home} do
      File.write!(Path.join(user, "config.toml"), """
      [provider]
      anthropic_reasoning_effort = "xhigh"

      [providers.basalt-local]
      type = "openai-compatible"

      [[providers.basalt-local.models]]
      id = "muse-glimmer"

      [scholar]
      key = "x"
      """)

      File.write!(Path.join(home, "config.toml"), """
      [provider]
      anthropic_reasoning_effort = "medium"

      [providers.gone]
      type = "openai-compatible"
      """)

      assert :ok = HomeFiles.follow_providers(home, user)
      got = File.read!(Path.join(home, "config.toml"))
      assert got =~ ~s(anthropic_reasoning_effort = "medium")
      assert got =~ "[providers.basalt-local]"
      assert got =~ "[[providers.basalt-local.models]]"
      assert got =~ ~s(id = "muse-glimmer")
      refute got =~ "providers.gone"
      refute got =~ "[scholar]"

      # a second launch changes nothing
      before = File.stat!(Path.join(home, "config.toml"))
      assert :ok = HomeFiles.follow_providers(home, user)
      assert File.read!(Path.join(home, "config.toml")) == got
      assert File.stat!(Path.join(home, "config.toml")).size == before.size
    end

    test "no user config, a linked config or the user's own home leave the file alone", %{from: user, to: home} do
      File.write!(Path.join(home, "config.toml"), "[provider]\n")
      assert :ok = HomeFiles.follow_providers(home, user)
      assert File.read!(Path.join(home, "config.toml")) == "[provider]\n"

      File.write!(Path.join(user, "config.toml"), "[providers.a]\ntype = \"x\"\n")
      assert :ok = HomeFiles.follow_providers(user, user)
      assert File.read!(Path.join(user, "config.toml")) == "[providers.a]\ntype = \"x\"\n"

      File.rm!(Path.join(home, "config.toml"))
      File.ln_s!(Path.join(user, "config.toml"), Path.join(home, "config.toml"))
      assert :ok = HomeFiles.follow_providers(home, user)
      assert {:ok, _} = File.read_link(Path.join(home, "config.toml"))
    end

    test "with no profiles on either side the copy is untouched", %{from: user, to: home} do
      File.write!(Path.join(user, "config.toml"), "[provider]\n")
      File.write!(Path.join(home, "config.toml"), "[provider]\nx = 1\n\n\n")
      assert :ok = HomeFiles.follow_providers(home, user)
      assert File.read!(Path.join(home, "config.toml")) == "[provider]\nx = 1\n\n\n"
    end
  end
end
