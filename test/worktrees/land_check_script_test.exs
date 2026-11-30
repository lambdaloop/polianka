defmodule Polianka.Worktrees.LandCheckScriptTest do
  # A land runs the main checkout's copy of scripts/land_check.sh with the tree as its cwd. The script must
  # check that tree; it used to cd into the checkout that holds the script, so the tests never ran on the tree.
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  @script Path.expand("../../scripts/land_check.sh", __DIR__)

  setup do
    base = Path.join(System.tmp_dir!(), "land_check_script_#{System.unique_integer([:positive])}")
    main = Path.join(base, "main")
    tree = Path.join(base, "tree")
    bin = Path.join(base, "bin")
    for dir <- [Path.join(main, "scripts"), Path.join(tree, "scripts"), bin], do: File.mkdir_p!(dir)

    File.cp!(@script, Path.join(main, "scripts/land_check.sh"))
    exe(Path.join(bin, "mix"), "exit 0\n")
    exe(Path.join(tree, "scripts/test_partitioned.sh"), "echo ran > \"$(pwd -P)/partitioned.marker\"\n")
    File.write!(Path.join(tree, "mix.exs"), "")

    git!(tree, ["init", "-q", "-b", "main"])
    git!(tree, ["add", "-A"])
    git!(tree, ["-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "init"])
    on_exit(fn -> File.rm_rf!(base) end)

    {:ok, tree: tree, main: main, bin: bin}
  end

  test "the check runs in the tree it is started from, not in the checkout that holds the script",
       %{tree: tree, main: main, bin: bin} do
    {out, status} =
      System.cmd("sh", [Path.join(main, "scripts/land_check.sh")],
        cd: tree,
        env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}],
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert File.exists?(Path.join(tree, "partitioned.marker"))
    refute File.exists?(Path.join(main, "partitioned.marker"))
  end

  defp exe(path, body) do
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true, env: Polianka.SafeEnv.env())
    out
  end
end
