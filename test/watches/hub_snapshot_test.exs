defmodule Polianka.Watches.Hub.SnapshotTest do
  use ExUnit.Case, async: true
  alias Polianka.Watches.Hub.Snapshot

  defp snap(armed, guards \\ %{}, buf \\ %{}), do: %{armed: armed, guards: guards, wake_buf: buf}

  test "a change is sent as the entries that changed and the keys that went" do
    old = snap(%{"w1" => 1, "w2" => 2, "w3" => 3}, %{"g" => :a}, %{"o" => [1]})
    new = snap(%{"w1" => 1, "w2" => 20, "w4" => 4}, %{"g" => :a}, %{})

    assert %{armed: {%{"w2" => 20, "w4" => 4}, ["w3"]}, guards: {%{}, []}, wake_buf: {%{}, ["o"]}} =
             Snapshot.delta(old, new)
  end

  test "patching what is stored with the delta gives the new snapshot" do
    old = snap(%{"w1" => 1, "w2" => 2}, %{"g" => :a}, %{"o" => [1]})
    new = snap(%{"w2" => 22, "w3" => 3}, %{"h" => :b}, %{"o" => [1, 2]})
    assert Snapshot.patch(old, Snapshot.delta(old, new)) == new
  end

  test "an unchanged snapshot has an empty delta, and a first one (no old) is all new" do
    s = snap(%{"w1" => 1})
    assert %{armed: {%{}, []}} = Snapshot.delta(s, s)
    assert %{armed: {%{"w1" => 1}, []}} = Snapshot.delta(nil, s)
  end

  test "the snapshot of a hub state keeps the items of each wake batch" do
    st = %{armed: %{"w" => 1}, guards: %{}, wake_buf: %{"o" => %{items: [:x], t: 1}}}
    assert Snapshot.of(st) == snap(%{"w" => 1}, %{}, %{"o" => [:x]})
  end
end
