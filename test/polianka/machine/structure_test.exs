defmodule Polianka.Machine.StructureTest do
  @moduledoc "Issue 4: release actions never run inside a topic sandbox (exit 6 there); only the machine agent runs them."
  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)

  test "topic node code never calls the release steps or the release launcher" do
    offenders =
      for f <- Path.wildcard(Path.join(@root, "lib/polianka/topic_node/**/*.ex")),
          src = File.read!(f),
          Regex.match?(~r{Polianka\.Machine\.(Release|Steps)|polianka-release\b}, src),
          do: Path.relative_to(f, @root)

    assert offenders == []
  end

  test "only the machine agent runs the release steps" do
    callers =
      for f <- Path.wildcard(Path.join(@root, "lib/**/*.ex")),
          not String.starts_with?(Path.relative_to(f, @root), "lib/polianka/machine/"),
          Regex.match?(~r{Machine\.Steps|bin/polianka-release\b}, File.read!(f)),
          do: Path.relative_to(f, @root)

    assert callers == []
  end

  test "bin/polianka-release refuses to run in a topic sandbox" do
    {out, code} =
      System.cmd(Path.join(@root, "bin/polianka-release"), ["current"],
        env: [{"POLIANKA_ROLE", "topic"}],
        stderr_to_stdout: true
      )

    assert code == 4, out
  end
end
