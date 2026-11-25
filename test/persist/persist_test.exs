defmodule Polianka.PersistTest do
  use ExUnit.Case, async: true
  alias Polianka.Persist

  @moduletag :tmp_dir

  test "put writes the same bytes as JSON.encode!, get/update/delete/list", %{tmp_dir: d} do
    f = Path.join(d, "sub/project_roots.json")
    v = %{"t" => ["/a"]}
    :ok = Persist.put(:project_roots, f, v)
    assert File.read!(f) == JSON.encode!(v)
    assert Persist.get(:project_roots, f) == v
    assert Persist.update(:project_roots, f, &Map.put(&1, "u", [])) == %{"t" => ["/a"], "u" => []}
    :ok = Persist.delete(:project_roots, f)
    assert Persist.get(:project_roots, f) == %{}
  end

  test "garbage decodes to the default; list finds request files", %{tmp_dir: d} do
    File.write!(Path.join(d, "g.json"), "not json")
    assert Persist.get(:broker_grants, Path.join(d, "g.json")) == %{}
    Persist.put(:broker_request, Path.join(d, "b.json"), %{"id" => "b"})
    assert Persist.list(:broker_request, d) |> Enum.map(&Path.basename/1) == ["b.json", "g.json"]
  end

  test "unknown kind raises" do
    assert_raise ArgumentError, fn -> Persist.get(:nope, "/x") end
  end

  test "var copy fixtures decode and survive a grants record round trip", %{tmp_dir: d} do
    fx = Path.join(__DIR__, "var_copy")
    File.cp_r!(fx, d)
    assert %{"g1" => %{"state" => "open"}} = Persist.get(:broker_grants, Path.join(d, "broker_grants.json"))
    assert %{"topic1" => ["/p"]} = Persist.get(:project_roots, Path.join(d, "project_roots.json"))
    assert %{"id" => "r1"} = Persist.get(:broker_request, Path.join(d, "broker/r1.json"))
    g = Polianka.Broker.Grants.record(Path.join(d, "broker_grants.json"), %{"op" => "revoked", "grant" => "g1"})
    assert g["g1"]["state"] == "revoked"
  end
end
