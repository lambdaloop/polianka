defmodule Polianka.Broker.FloorTest do
  @moduledoc "The hard floor: hub data writes and node cookie reads, nothing else."
  use ExUnit.Case, async: true
  alias Polianka.Broker.Floor

  @moduletag :tmp_dir

  setup ctx do
    home = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "home"))
    data = Path.join(ctx.tmp_dir, "data")
    for d <- ["projects/x", ".ssh", ".config/gh"], do: File.mkdir_p!(Path.join(home, d))
    File.mkdir_p!(data)
    %{home: home, data: data}
  end

  defp check(req, ctx), do: Floor.check(req, home: ctx.home, homes: [], floor: [ctx.data])

  test "the home, credentials, / and system dirs are above the floor now", ctx do
    for p <- [ctx.home, Path.join(ctx.home, ".ssh"), Path.join(ctx.home, ".config/gh"), "/", "/etc/hosts", "/usr/lib"] do
      assert :ok = check(%{"paths" => [p]}, ctx), p
    end

    assert :ok = check(%{"argv" => ["/bin/bash", "-c", "true"], "cwd" => "/usr"}, ctx)
  end

  test "the hub data dir is on the floor with everything below it", ctx do
    assert {:floor, why} = check(%{"paths" => [Path.join(ctx.data, "core.db")]}, ctx)
    assert why =~ "hard floor"
    assert {:floor, _} = check(%{"argv" => ["ls"], "cwd" => ctx.data}, ctx)
    assert {:floor, _} = check(%{"argv" => ["rm", Path.join(ctx.data, "x")]}, ctx)
  end

  test "node cookies are on the floor, named as ~ or absolute", ctx do
    assert {:floor, _} = check(%{"argv" => ["cat", "~/.erlang.cookie"]}, ctx)
    assert {:floor, _} = check(%{"paths" => [Path.join(ctx.home, ".erlang.cookie")]}, ctx)
  end

  test "words after ssh and URLs name remote things, not local paths", ctx do
    assert :ok = check(%{"argv" => ["ssh", "login1", "rm", "-rf", ctx.data]}, ctx)
    assert :ok = check(%{"argv" => ["git", "push", "https://example.org" <> ctx.data]}, ctx)
  end

  test "a symlink into the floor is the floor", ctx do
    link = Path.join(ctx.home, "projects/link")
    File.ln_s!(ctx.data, link)
    assert {:floor, _} = check(%{"paths" => [Path.join(link, "core.db")]}, ctx)
  end

  test "write scopes: inside or holding the hub dir is refused, a sibling scope is fine", ctx do
    opts = [home: ctx.home, homes: [], floor: [ctx.data]]
    assert {:floor, _} = Floor.check_scope([Path.join(ctx.data, "**")], opts)
    assert {:floor, _} = Floor.check_scope([Path.join(Path.dirname(ctx.data), "**")], opts)
    assert :ok = Floor.check_scope([Path.join(ctx.home, "**")], opts)
    assert :ok = Floor.check_scope([Path.join(ctx.home, ".ssh")], opts)
  end

  test "group homes' cookies are on the floor too", %{tmp_dir: dir} = ctx do
    group = Path.join(dir, "groups/g/home/me") |> tap(&File.mkdir_p!/1) |> Polianka.TestPaths.real()
    opts = [home: ctx.home, homes: [group], floor: []]
    assert {:floor, _} = Floor.check(%{"paths" => [Path.join(group, ".erlang.cookie")]}, opts)
    assert :ok = Floor.check(%{"paths" => [Path.join(group, ".ssh/id_x")]}, opts)
  end
end
