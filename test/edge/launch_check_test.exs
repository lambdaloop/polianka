defmodule Polianka.Edge.LaunchCheckTest do
  # A launch is refused, with a clear error, when its working folder is empty or relative, or when its sandbox does not
  # bind writable a folder its access record grants for writing.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.LaunchCheck

  setup do
    dir = Path.join(System.tmp_dir!(), "lchk-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "repo"))
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  test "the working folder must be a non-empty absolute path", %{dir: dir} do
    s = %{"id" => "s1"}
    assert LaunchCheck.cwd(s, dir) == :ok
    assert {:error, "launch refused: the working folder is empty" <> _} = LaunchCheck.cwd(s, "")
    assert {:error, "launch refused: the working folder is empty" <> _} = LaunchCheck.cwd(s, nil)

    assert {:error, "launch refused: the working folder \"sub/dir\" is not an absolute path"} =
             LaunchCheck.cwd(s, "sub/dir")
  end

  test "a record whose write grants are all bound passes, a gap is named", %{dir: dir} do
    repo = Path.join(dir, "repo")
    inp = %{access: %{"write" => [repo <> "/**"], "data_write" => []}, cwd: repo}
    bound = fn inp -> %{rw: [repo], effective: %{tmp: nil}, inputs: inp} end
    unbound = fn inp -> %{rw: [], effective: %{tmp: nil}, inputs: inp} end

    assert LaunchCheck.binds(inp, bound) == :ok
    assert {:error, why} = LaunchCheck.binds(inp, unbound)
    assert why =~ "does not bind writable" and why =~ repo
  end

  test "no sandbox input has nothing to bind" do
    assert LaunchCheck.binds(nil) == :ok
    assert LaunchCheck.run(%{"id" => "s1"}, cwd: "/x") == :ok
  end

  test "the audit row of a refused launch is an access.failed row" do
    payload = Polianka.Access.Audit.payload("access.failed", "s1", "launch refused: x", %{"stage" => "launch"})
    assert %{"action" => "access.failed", "session" => "s1", "why" => %{"summary" => "launch refused: x"}} = payload
  end
end
