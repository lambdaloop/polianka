defmodule Polianka.Boundary.TaskFileTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Polianka.Boundary.TaskFile

  test "build.json: gates list, empty on other shapes, refusal for a non-map" do
    assert {:ok, [%{"spec_path" => "a"}]} = TaskFile.parse_build(%{"gates" => [%{"spec_path" => "a"}, 3, "x"]})
    assert {:ok, []} = TaskFile.parse_build(nil)
    assert {:ok, []} = TaskFile.parse_build(%{"gates" => "no"})
    assert {:error, :not_a_map} = TaskFile.parse_build([1])
  end

  test "tasks.json: specs list, the single-spec shape and a missing tasks list" do
    assert {:ok, [%{"spec_path" => "a", "tasks" => [%{"id" => "B1"}]}, %{"spec_path" => "b", "tasks" => []}]} =
             TaskFile.parse_tasks(%{
               "specs" => [%{"spec_path" => "a", "tasks" => [%{"id" => "B1"}, 7]}, %{"spec_path" => "b"}, "junk"]
             })

    assert {:ok, [%{"spec_path" => "a", "spec_sha" => "s", "tasks" => []}]} =
             TaskFile.parse_tasks(%{"spec_path" => "a", "spec_sha" => "s"})

    assert {:ok, []} = TaskFile.parse_tasks(%{"schema" => "x"})
    assert {:error, :not_a_map} = TaskFile.parse_tasks("junk")
  end

  property "never raises, always a list of maps with list tasks" do
    check all(t <- StreamData.term()) do
      with {:ok, specs} <- TaskFile.parse_tasks(t), do: assert(Enum.all?(specs, &(is_map(&1) and is_list(&1["tasks"]))))
      with {:ok, gates} <- TaskFile.parse_build(t), do: assert(Enum.all?(gates, &is_map/1))
    end
  end
end
