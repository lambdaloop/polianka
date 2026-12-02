defmodule Polianka.Tools.Hub.SpawnAccessArgTest do
  @moduledoc """
  The manager of segmentation-scorer (12-02 19:05Z) spawned with an access argument, an absolute cwd and then
  a relative cwd with absolute write paths, and got `hub_spawn: hub_spawn: ...` and `argument error`. The error
  must name exactly what to change.
  """
  use ExUnit.Case, async: false
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_spawn_arg"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, name: "t", folder: "/w")
    :ok
  end

  defp spawn_call(n, args), do: ToolHost.call(@topic, n, "hub_spawn", args, @root)

  test "an absolute cwd is refused once, naming the fix" do
    r =
      spawn_call(1, %{
        "task" => "x",
        "name" => "a",
        "access" => %{"cwd" => "/groups/x/segmentation", "write" => ["out/"]}
      })

    refute r["ok"]
    text = inspect(r)
    assert text =~ "relative"
    refute text =~ "hub_spawn: hub_spawn:"
  end

  test "no topic folder, relative cwd, absolute writes (the real topic had no folder)" do
    ToolHost.topic("tp_nofolder", @root, name: "t2")

    r =
      ToolHost.call(
        "tp_nofolder",
        3,
        "hub_spawn",
        %{
          "task" => "x",
          "name" => "c",
          "access" => %{"cwd" => "segmentation-scorer", "write" => ["/groups/x/segmentation/segmentation-scorer/out"]}
        },
        @root
      )

    refute inspect(r) =~ "argument error", inspect(r)
  end

  test "the manager's exact retry: access_tags read+jobs, start true, access object, done_when" do
    args = %{
      "access" => %{
        "commit" => false,
        "cwd" => "segmentation-scorer",
        "network" => "off",
        "write" => ["/groups/x/segmentation/segmentation-scorer/dev/sessions/iou/**"]
      },
      "access_tags" => ["read", "jobs"],
      "done_when" => ["a", "b"],
      "done_when_note" => "Budget about 2 hours",
      "intent" => "spawn",
      "name" => "iou",
      "pace" => "solo",
      "start" => true,
      "task" => "Work out it. Repo: /groups/x/segmentation/segmentation-scorer."
    }

    r = spawn_call(4, args)
    refute inspect(r) =~ "argument error", inspect(r)
  end

  test "a relative cwd with absolute write paths is not an argument error" do
    args = %{
      "task" =>
        "Repo: segmentation-scorer. Read /groups/x/segmentation/segmentation-scorer/src and write results to /groups/x/segmentation/segmentation-scorer/out/r.csv, see /tmp/x.log",
      "name" => "b",
      "access" => %{"cwd" => "segmentation-scorer", "write" => ["/groups/x/segmentation/segmentation-scorer/out"]}
    }

    r = spawn_call(2, args)
    refute inspect(r) =~ "argument error", inspect(r)
  end
end
