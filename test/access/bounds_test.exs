defmodule Polianka.Access.BoundsTest do
  use ExUnit.Case, async: true
  alias Polianka.Access.Bounds

  @root "/groups/x/home/y/projects/pi/repo"
  setup do
    dir = Path.join(System.tmp_dir!(), "bounds-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  test "every mode and role gets the topic's roots, folder and cwd; managers and the root do not", %{dir: dir} do
    b = %{roots: [@root], job_hosts: []}

    for {mode, role} <- [{"build", "builder"}, {"research", "researcher"}, {"audit", "auditor"}, {"build", "reviewer"}] do
      acc = Bounds.launch_access(%{"write" => ["src/**"]}, mode, role, b, dir, "/wt/a")
      assert acc["write"] == ["src/**", "/wt/a", @root <> "/**", dir <> "/**"]
      assert acc["commit"] == true and acc["network"] == "on"
    end

    for role <- ["manager", "root"] do
      declared = %{"write" => ["x/**"]}
      assert Bounds.launch_access(declared, "manager", role, b, dir, "/wt/a") == declared
    end
  end

  test "a session without a declared write list keeps its cwd as the default write", %{dir: dir} do
    acc = Bounds.launch_access(%{}, "ops", "worker", %{roots: [@root]}, dir, "/wt/a")
    assert acc["write"] == ["/wt/a", @root <> "/**", dir <> "/**"]
  end

  test "a write declared as one string is kept, not replaced by the cwd", %{dir: dir} do
    acc = Bounds.launch_access(%{"write" => "src/**"}, "build", "builder", %{roots: [@root]}, dir, "/wt/a")
    assert acc["write"] == ["src/**", "/wt/a", @root <> "/**", dir <> "/**"]
  end

  test "write: false on a child still gets the topic bounds (one rule for every session)", %{dir: dir} do
    acc = Bounds.launch_access(%{"write" => false}, "research", "researcher", %{roots: [@root]}, dir, nil)
    assert acc["write"] == [@root <> "/**", dir <> "/**"]
  end

  test "job hosts of the bounds are carried into the launch access" do
    acc = Bounds.launch_access(%{}, "build", "builder", %{roots: [], job_hosts: ["login2: bsub bjobs"]}, nil, "/wt")
    assert acc["job_hosts"] == ["login2: bsub bjobs"]
  end

  test "proposed bounds are the topic folder plus write folders outside it" do
    assert Bounds.proposed("/groups/x/home/y/projects/pi/jcode", %{
             "write" => ["/groups/x/home/y/projects/pi/polianka-elixir/**", "dev/**"]
           }) ==
             ["/groups/x/home/y/projects/pi/jcode", "/groups/x/home/y/projects/pi/polianka-elixir"]

    assert Bounds.proposed("/", %{}) == []
    assert Bounds.proposed(nil, nil) == []
  end
end
