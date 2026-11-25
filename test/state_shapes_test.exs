defmodule Polianka.StateShapesTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Polianka.StateShapes, as: SS

  @snap %{"Polianka.Foo" => {"1", ["a", "b"]}, "Polianka.Map" => {"2", nil}}

  test "render and parse round-trip the snapshot" do
    assert SS.parse(SS.render(@snap)) == @snap
  end

  test "an unchanged snapshot passes" do
    assert SS.check(@snap, @snap) == :ok
  end

  test "a field added without a @vsn bump fails and names the field" do
    current = Map.put(@snap, "Polianka.Foo", {"1", ["a", "b", "c"]})

    assert {:error, [msg]} = SS.check(current, @snap)
    assert msg =~ "Polianka.Foo"
    assert msg =~ "added c"
    assert msg =~ "without a @vsn bump"
  end

  test "a map-state module gaining a struct without a bump fails" do
    current = Map.put(@snap, "Polianka.Map", {"2", ["x"]})
    assert {:error, [msg]} = SS.check(current, @snap)
    assert msg =~ "Polianka.Map"
  end

  test "a bump is stale until the snapshot is updated, then passes" do
    current = Map.put(@snap, "Polianka.Foo", {"2", ["a", "b", "c"]})

    assert {:error, [msg]} = SS.check(current, @snap)
    assert msg =~ "differs from the snapshot"
    assert SS.check(current, SS.parse(SS.render(current))) == :ok
  end

  test "a field change with a bump passes once the snapshot is updated" do
    current = Map.put(@snap, "Polianka.Foo", {"2", ["a"]})
    assert SS.check(current, SS.parse(SS.render(current))) == :ok
  end

  test "a new @vsn module and a removed one both fail" do
    added = Map.put(@snap, "Polianka.New", {"1", []})
    assert {:error, [new_msg]} = SS.check(added, @snap)
    assert new_msg =~ "Polianka.New"

    removed = Map.delete(@snap, "Polianka.Map")
    assert {:error, [gone_msg]} = SS.check(removed, @snap)
    assert gone_msg =~ "Polianka.Map"
  end

  test "current_shapes finds a struct module and its @vsn in a compile dir" do
    dir = Mix.Project.compile_path()
    shapes = SS.current_shapes(dir)

    assert {vsn, fields} = shapes["Polianka.Watches.Watch"] || {nil, nil}
    assert is_binary(vsn)
    assert is_list(fields) or is_nil(fields)
  end
end
