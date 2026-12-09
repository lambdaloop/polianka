defmodule Polianka.TopicNode.HalfLoadTest do
  use ExUnit.Case, async: true

  alias Polianka.TopicNode.HalfLoad

  setup do
    id = "half-#{System.unique_integer([:positive])}"
    on_exit(fn -> HalfLoad.clear(id) end)
    %{id: id}
  end

  test "an applied load is refused once the node is marked, a check still runs", %{id: id} do
    assert HalfLoad.check(id, true) == :ok
    HalfLoad.mark(id, "boom")
    assert {:error, "needs a restart: " <> _} = HalfLoad.check(id, true)
    assert HalfLoad.check(id, false) == :ok
  end

  test "the first reason is kept", %{id: id} do
    HalfLoad.mark(id, "first")
    HalfLoad.mark(id, "second")
    assert {:error, msg} = HalfLoad.check(id, true)
    assert msg =~ "(first)"
  end

  test "marking one node leaves the others loadable", %{id: id} do
    HalfLoad.mark(id, "boom")
    assert HalfLoad.check(id <> "-other", true) == :ok
  end
end
