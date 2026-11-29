defmodule Polianka.Broker.GrantsReadErrorTest do
  use ExUnit.Case, async: false

  alias Polianka.Broker.Grants
  alias Polianka.Persist

  @tag :tmp_dir
  test "B153: a failed projection read is an error, not a store overwritten by one grant", %{tmp_dir: dir} do
    path = Path.join(dir, "broker_grants.json")
    created = fn id -> %{"op" => "created", "grant" => id, "class" => "jobs", "scope" => %{"topic" => "t"}} end

    if Process.whereis(Polianka.Persist.Db) do
      Grants.record(path, created.("g1"))
      Grants.record(path, created.("g2"))
      assert Map.keys(Grants.load(path)) |> Enum.sort() == ["g1", "g2"]
      assert {:ok, _} = Persist.get_checked(:broker_grants, path)
    else
      # no store running: every read fails, and recording must refuse instead of writing one grant
      assert {:error, :not_running} = Persist.get_checked(:broker_grants, path)
      assert {:error, :not_running} = Grants.record(path, created.("g1"))
    end
  end
end
