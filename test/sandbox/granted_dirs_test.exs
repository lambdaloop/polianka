defmodule Polianka.Sandbox.GrantedDirsTest do
  @moduledoc """
  A granted dir inside the read-only dev overlay is bound once. A bind nested in another bind is a
  mountpoint, and rmdir of a mountpoint fails with EBUSY even when it is empty, so a granted child of a
  granted parent gets no bind of its own. A read-only overlay under a granted dir is applied after that
  dir's bind, so the bind does not make it writable again.
  """
  use ExUnit.Case, async: true
  alias Polianka.Sandbox
  alias Polianka.Sandbox.Session, as: SbSession

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-gd-#{System.unique_integer([:positive])}")
    for d <- ~w(run home uhome topic/.git repo/.git/hooks repo/lib repo/test), do: File.mkdir_p!(Path.join(dir, d))
    File.write!(Path.join(dir, "repo/.git/config"), "")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp inp(dir, access, extra \\ []) do
    SbSession.input(
      [
        id: "s1",
        access: access,
        repo: Path.join(dir, "topic"),
        cwd: Path.join(dir, "topic"),
        home: Path.join(dir, "home"),
        run: Path.join(dir, "run"),
        user_home: Path.join(dir, "uhome"),
        landlock: nil,
        git_repos: [Path.join(dir, "repo")]
      ] ++ extra
    )
  end

  defp bind_dsts(spec, op), do: for(b <- spec.binds, b.op == op, do: b.dst)

  test "a granted child of a granted parent gets no bind of its own", %{dir: dir} do
    parent = Path.join(dir, "topic/dev/worktrees")
    child = Path.join(parent, "empty1")
    File.mkdir_p!(child)
    spec = Sandbox.build(Map.put(inp(dir, %{"write" => ["**", parent, child]}), :argv, []))
    assert parent in bind_dsts(spec, "bind")
    refute child in bind_dsts(spec, "bind")
  end

  test "a child-only grant keeps its own bind (its parent is read-only)", %{dir: dir} do
    child = Path.join(dir, "topic/dev/worktrees/empty1")
    File.mkdir_p!(child)
    spec = Sandbox.build(Map.put(inp(dir, %{"write" => ["**", child]}), :argv, []))
    assert child in bind_dsts(spec, "bind")
  end

  test "a read-only overlay under a granted parent is applied after the parent's bind", %{dir: dir} do
    parent = Path.join(dir, "topic/dev/worktrees")
    wt = Path.join(parent, "wt1")
    File.mkdir_p!(wt)
    File.write!(Path.join(wt, ".git"), "gitdir: x\n")
    git = Path.join(wt, ".git")

    spec = Sandbox.build(inp(dir, %{"write" => ["**", parent]}) |> Map.put(:argv, []) |> Map.put(:extra_ro, [git]))

    i_parent = Enum.find_index(spec.binds, &(&1.op == "bind" and &1.dst == parent))
    i_ro = Enum.find_index(spec.binds, &(&1.op == "ro-bind" and &1.dst == git))
    assert i_parent && i_ro
    assert i_ro > i_parent
  end
end
