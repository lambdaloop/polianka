defmodule Polianka.Upgrade.SessionPickHeldTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server
  alias Polianka.Session.Server.Data

  test "a v7 Data from before pick_held migrates to the full v8 struct and keeps its fields" do
    old = %Data{id: "s1", vsn: 7} |> Map.delete(:pick_held)
    assert {:ok, :idle, %Data{pick_held: %{}, id: "s1", vsn: 8} = d} = Server.code_change(:v, :idle, old, :hot_load)
    assert map_size(d) == map_size(Data.__struct__())
  end

  test "a full v7 Data with pick_held comes out as v8 with the same fields" do
    d = %Data{id: "s1", vsn: 7, pick_held: %{"p" => 1}}
    assert {:ok, :idle, %Data{vsn: 8, id: "s1", pick_held: %{"p" => 1}}} = Server.code_change(:v, :idle, d, :hot_load)
  end

  test "a full v8 Data passes through unchanged" do
    d = %Data{id: "s1", vsn: 8, pick_held: %{"p" => 1}}
    assert {:ok, :idle, ^d} = Server.code_change(:v, :idle, d, :hot_load)
  end
end
