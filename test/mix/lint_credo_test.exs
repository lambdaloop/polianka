defmodule Mix.Tasks.Lint.CredoTest do
  # lint.credo exports only the base files credo reads: `.credo.exs` and the top-level paths its `included` names
  use ExUnit.Case, async: true

  alias Mix.Tasks.Lint.Credo, as: LintCredo

  @moduletag :tmp_dir

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [])
    String.trim(out)
  end

  defp repo!(dir, credo) do
    git!(dir, ~w(init -q -b main))
    git!(dir, ~w(config user.email t@t))
    git!(dir, ~w(config user.name t))

    for {path, body} <- [
          {".credo.exs", credo},
          {"lib/a.ex", "a"},
          {"test/a_test.exs", "t"},
          {"scripts/x.sh", "x"},
          {"mix.exs", "m"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), body)
    end

    git!(dir, ~w(add -A))
    git!(dir, ~w(commit -q -m init))
    git!(dir, ~w(rev-parse HEAD))
  end

  test "the export holds .credo.exs and the included top-level paths, nothing else", %{tmp_dir: tmp} do
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(repo)
    sha = repo!(repo, ~s(%{configs: [%{name: "default", files: %{included: ["lib/", "test/"]}}]}))
    # a later edit in the checkout is not part of the base
    File.write!(Path.join(repo, "lib/a.ex"), "changed")

    assert LintCredo.paths(sha, repo) == [".credo.exs", "lib", "test"]

    out = Path.join(tmp, "out")
    LintCredo.export!(sha, out, repo)
    assert File.read!(Path.join(out, "lib/a.ex")) == "a"
    assert File.read!(Path.join(out, "test/a_test.exs")) == "t"
    refute File.exists?(Path.join(out, "scripts"))
    refute File.exists?(Path.join(out, "mix.exs"))
    refute File.exists?(out <> ".tar")
  end

  test "an included pattern that is not a plain path exports the whole tree", %{tmp_dir: tmp} do
    sha = repo!(tmp, ~s(%{configs: [%{name: "default", files: %{included: ["lib/", ~r"/scripts/"]}}]}))
    assert LintCredo.paths(sha, tmp) == [".credo.exs", "lib", "mix.exs", "scripts", "test"]
  end
end
