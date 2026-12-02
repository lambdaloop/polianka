defmodule Polianka.Tools.Hub.SpawnCwdTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Hub.{SpawnCwd, SpawnPlan}

  defp cwd_of(c), do: SpawnPlan.access(%{"cwd" => c}, "research", nil)

  test "relative forms of the same folder all resolve" do
    for c <- ["sub", "sub/", "./sub", "./sub/", "sub/./x"] do
      assert {:ok, acc} = cwd_of(c)
      assert acc["cwd"] in ["sub", "sub/x"], "#{c} gave #{inspect(acc["cwd"])}"
    end

    for c <- [".", "./", "", "  "] do
      assert {:ok, acc} = cwd_of(c)
      refute Map.has_key?(acc, "cwd")
    end
  end

  test "a path that climbs out or is absolute is still refused" do
    assert {:error, "access: cwd" <> _} = cwd_of("../x")
    assert {:error, "access: cwd" <> _} = cwd_of("sub/../../x")
    assert {:error, "access: cwd" <> _} = cwd_of("/abs")
  end

  test "an absolute folder inside the root becomes relative, outside stays absolute" do
    root = "/work/topic"
    rel = fn c -> SpawnCwd.relativize(%{"access" => %{"cwd" => c}}, root)["access"]["cwd"] end

    assert rel.("/work/topic/sub/dir") == "sub/dir"
    assert rel.("/work/topic/sub/") == "sub"
    assert rel.("/work/topic") == "."
    assert rel.("/work/topic/../other") == "/work/topic/../other"
    assert rel.("/work/topic-other/x") == "/work/topic-other/x"
    assert rel.("/elsewhere") == "/elsewhere"
    assert rel.("sub") == "sub"
  end

  test "no access map or no root leaves the arguments alone" do
    assert SpawnCwd.relativize(%{"task" => "x"}, "/r") == %{"task" => "x"}
    a = %{"access" => %{"cwd" => "/r/x"}}
    assert SpawnCwd.relativize(a, nil) == a
  end
end
