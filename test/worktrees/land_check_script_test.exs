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

    {:ok, tree: tree, main: main, bin: bin, base: base}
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

  # A diff that touches jcode/ runs cargo and the protocol tests beside lint and the tests, in their own session.
  test "a failing jcode stage fails the check and stops the tests still running",
       %{tree: tree, main: main, bin: bin} do
    jcode_change!(tree)
    exe(Path.join(bin, "cargo"), "echo cargo \"$@\"; exit 7\n")
    slow_tests!(tree)

    {out, status} = land_check(main, tree, bin)

    assert status == 7, out
    assert out =~ "== jcode: "
    assert out =~ "cargo check --offline --quiet -p jcode --all-targets"
    # killed at once or after writing "started": never ran to the end
    assert File.read(Path.join(tree, "partitioned.marker")) in [{:ok, "started\n"}, {:error, :enoent}]
  end

  test "a passing jcode stage reports after lint and the tests, and the check passes",
       %{tree: tree, main: main, bin: bin} do
    jcode_change!(tree)
    exe(Path.join(bin, "cargo"), "exit 0\n")

    {out, status} = land_check(main, tree, bin)

    assert status == 0, out
    assert [_, after_lint] = String.split(out, "== lint: ")
    assert after_lint =~ ~r/== jcode: \d+ s, exit 0/
    assert after_lint =~ ~r/== jcode protocol: \d+ s, exit 0/
  end

  test "a failing lint stops the jcode stage still running", %{tree: tree, main: main, bin: bin} do
    jcode_change!(tree)
    exe(Path.join(bin, "mix"), "[ \"$1\" = lint ] && exit 5\nexit 0\n")
    exe(Path.join(bin, "cargo"), "sleep 60\n")

    {out, status} = land_check(main, tree, bin)

    assert status == 5, out
    assert out =~ "== jcode: stopped"
  end

  # A tree's _build links into its topic's node-local build dir; the jcode stage keeps cargo's target dir there,
  # shared between the topic's lands, and cleans the workspace crates out of it before each cargo run.
  test "the jcode stage shares the topic's cargo target and cleans the workspace crates out of it first",
       %{tree: tree, main: main, bin: bin, base: base} do
    topic = Path.join(base, "builds/topic")
    File.mkdir_p!(Path.join(topic, "tree/_build"))
    File.ln_s!(Path.join(topic, "tree/_build"), Path.join(tree, "_build"))
    jcode_change!(tree)
    fake_cargo!(bin, base, 0)

    {out, status} = land_check(main, tree, bin)

    target = Path.join(topic, "jcode-landcheck-target")
    assert status == 0, out
    assert out =~ "jcode: cargo target #{target}"

    assert cargo_calls(base) == [
             "metadata none",
             "clean --offline --quiet -p path+file:///x/jcode#1.0.0 -p path+file:///x/jcode/crates/a#a@0.1.0 #{target}",
             "check #{target}",
             "metadata none",
             "clean --offline --quiet -p path+file:///x/jcode#1.0.0 -p path+file:///x/jcode/crates/a#a@0.1.0 #{target}",
             "test #{target}"
           ]
  end

  test "when the workspace crates cannot be cleaned out of the shared target, cargo builds in jcode/target",
       %{tree: tree, main: main, bin: bin, base: base} do
    File.mkdir_p!(Path.join(base, "builds/topic/tree/_build"))
    File.ln_s!(Path.join(base, "builds/topic/tree/_build"), Path.join(tree, "_build"))
    jcode_change!(tree)
    fake_cargo!(bin, base, 3)

    {out, status} = land_check(main, tree, bin)

    assert status == 0, out
    assert "check none" in cargo_calls(base)
    assert "test none" in cargo_calls(base)
  end

  # LAND_CHECK_LOCAL points nowhere, so the jcode stage never touches the node's real build dirs.
  defp land_check(main, tree, bin) do
    System.cmd("sh", [Path.join(main, "scripts/land_check.sh")],
      cd: tree,
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"LAND_CHECK_LOCAL", Path.join(tree, "no-such-dir")}],
      stderr_to_stdout: true
    )
  end

  # cargo that logs each call with its target dir; `cargo clean` exits clean_rc.
  defp fake_cargo!(bin, base, clean_rc) do
    members = ~s("workspace_members":["path+file:///x/jcode#1.0.0","path+file:///x/jcode/crates/a#a@0.1.0"])

    exe(Path.join(bin, "cargo"), """
    case "$1" in
      metadata) echo '{"packages":[],#{members},"resolve":null}'; echo "metadata ${CARGO_TARGET_DIR:-none}" >>#{base}/cargo.log ;;
      clean) echo "$* ${CARGO_TARGET_DIR:-none}" >>#{base}/cargo.log; exit #{clean_rc} ;;
      *) echo "$1 ${CARGO_TARGET_DIR:-none}" >>#{base}/cargo.log ;;
    esac
    """)
  end

  defp cargo_calls(base), do: base |> Path.join("cargo.log") |> File.read!() |> String.split("\n", trim: true)

  # The tests run 60 s unless something stops them; the marker says whether they ran to the end.
  defp slow_tests!(tree) do
    exe(
      Path.join(tree, "scripts/test_partitioned.sh"),
      "echo started > partitioned.marker\nsleep 60\necho done >> partitioned.marker\n"
    )
  end

  defp jcode_change!(tree) do
    for dir <- ["jcode/elixir/jcode_protocol", "jcode/elixir/jcode_supervisor"], do: File.mkdir_p!(Path.join(tree, dir))
    File.write!(Path.join(tree, "jcode/elixir/jcode_protocol/x"), "x\n")
    git!(tree, ["checkout", "-q", "-b", "change"])
    git!(tree, ["add", "-A"])
    git!(tree, ["-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "jcode"])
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
