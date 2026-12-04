defmodule Polianka.TopicNode.RegistryTest do
  # architecture B5: the machine's registry of topics that live on nodes
  use ExUnit.Case, async: true
  alias Polianka.TopicNode.Registry

  @moduletag :tmp_dir

  test "put, read, lookup by slug and folder, delete", %{tmp_dir: dir} do
    assert Registry.read(dir) == %{}
    :ok = Registry.put(dir, "t1", %{"slug" => "alpha", "home" => "m1", "cwd" => "/work", "junk" => 1})
    :ok = Registry.put(dir, "t2", %{"slug" => "beta", "home" => "m1", "cwd" => "/work"})

    assert %{"t1" => %{"slug" => "alpha"} = e} = Registry.read(dir)
    refute Map.has_key?(e, "junk")
    assert {"t1", %{"home" => "m1"}} = Registry.lookup(dir, "alpha", "/work")
    assert nil == Registry.lookup(dir, "alpha", "/other")
    assert nil == Registry.lookup(dir, nil, "/work")

    :ok = Registry.delete(dir, "t1")
    assert Map.keys(Registry.read(dir)) == ["t2"]
  end

  test "deleting the last entry removes the file, so no route is left behind", %{tmp_dir: dir} do
    :ok = Registry.put(dir, "t1", %{"slug" => "alpha", "home" => "m1", "cwd" => "/work"})
    assert File.exists?(Registry.path(dir))
    :ok = Registry.delete(dir, "t1")
    refute File.exists?(Registry.path(dir))
    assert Registry.read(dir) == %{}
    assert :ok = Registry.delete(dir, "t1")
  end

  test "the file is plain JSON the bash side reads with jq", %{tmp_dir: dir} do
    :ok = Registry.put(dir, "t1", %{"slug" => "alpha", "home" => "m1", "cwd" => "/work"})
    assert {:ok, %{"t1" => %{"cwd" => "/work"}}} = dir |> Registry.path() |> File.read!() |> JSON.decode()
  end

  test "an unreadable file is an empty registry", %{tmp_dir: dir} do
    File.write!(Registry.path(dir), "not json")
    assert Registry.read(dir) == %{}
  end
end
