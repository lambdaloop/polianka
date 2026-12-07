defmodule Polianka.DeployJcodeTest do
  @moduledoc "scripts/deploy-jcode.sh: a new build that fails its health check goes back to the previous build, and the verdict says so."
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  @script Path.expand("../../scripts/deploy-jcode.sh", __DIR__)

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "jcode")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q"])
    File.write!(Path.join(repo, "README"), "one\n")
    git!(repo, ["add", "README"])
    git!(repo, ["-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "one"])

    builds = Path.join(dir, "builds")
    prev = Path.join(builds, "versions/prevbuild/jcode")
    write_stub(prev, "none")
    File.mkdir_p!(Path.join(builds, "current"))
    File.ln_s!(prev, Path.join(builds, "current/jcode"))
    File.write!(Path.join(builds, "current-version"), "prevbuild\n")

    %{
      dir: dir,
      repo: repo,
      sha: git!(repo, ["rev-parse", "HEAD"]),
      h: git!(repo, ["rev-parse", "--short=9", "HEAD"]),
      builds: builds,
      built: Path.join(dir, "built-jcode"),
      verdict: Path.join(dir, "verdict.json")
    }
  end

  test "a new build that answers --version becomes current, with an ok verdict", ctx do
    write_stub(ctx.built, "none")

    assert {out, 0} = deploy(ctx)
    assert out =~ "jcode current → #{ctx.h}"
    assert File.read!(Path.join(ctx.builds, "current-version")) == "#{ctx.h}\n"
    assert File.read_link!(Path.join(ctx.builds, "current/jcode")) == Path.join(ctx.builds, "versions/#{ctx.h}/jcode")
    assert File.read!(ctx.verdict) =~ ~s("ok":true)
  end

  test "a new build that fails its health check goes back to the previous build, and the verdict says so", ctx do
    write_stub(ctx.built, ctx.h)

    assert {out, 1} = deploy(ctx)
    assert out =~ "failed its health check"
    assert File.read_link!(Path.join(ctx.builds, "current/jcode")) == Path.join(ctx.builds, "versions/prevbuild/jcode")
    assert File.read!(Path.join(ctx.builds, "current-version")) == "prevbuild\n"

    verdict = File.read!(ctx.verdict)
    assert verdict =~ ~s("ok":false)
    assert verdict =~ "failed its health check: rolled back to prevbuild"
  end

  test "a rollback whose previous build is also unhealthy says so in the verdict", ctx do
    write_stub(ctx.built, ctx.h)
    write_stub(Path.join(ctx.builds, "versions/prevbuild/jcode"), "prevbuild")

    assert {_out, 1} = deploy(ctx)
    assert File.read!(ctx.verdict) =~ "rolled back to prevbuild, which is not healthy either"
  end

  test "a failed health check with no previous build exits 1 and says there is nothing to roll back to", ctx do
    File.rm!(Path.join(ctx.builds, "current/jcode"))
    write_stub(ctx.built, ctx.h)

    assert {_out, 1} = deploy(ctx)
    assert File.read!(ctx.verdict) =~ "no previous build to roll back to"
  end

  test "a source that changes during the build is rebuilt before install", ctx do
    write_stub(ctx.built, "none")
    File.mkdir_p!(Path.join(ctx.repo, "crates"))
    File.write!(Path.join(ctx.repo, "crates/a.rs"), "fn a() {}\n")
    git!(ctx.repo, ["add", "crates/a.rs"])
    git!(ctx.repo, ["-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "two"])
    ctx = %{ctx | sha: git!(ctx.repo, ["rev-parse", "HEAD"]), h: git!(ctx.repo, ["rev-parse", "--short=9", "HEAD"])}
    count = Path.join(ctx.dir, "builds-run")
    # the first build sees the file change under it (as a late NFS update does), the second one does not
    cmd = Path.join(ctx.dir, "build.sh")
    File.write!(cmd, "echo x >> #{count}\n[ $(wc -l < #{count}) = 1 ] && sleep 1 && touch crates/a.rs\ntrue\n")
    File.chmod!(cmd, 0o755)

    assert {out, 0} = deploy(ctx, cmd)
    assert out =~ "sources changed during the build, rebuilding"
    assert File.read!(count) == "x\nx\n"
  end

  defp deploy(ctx, build \\ "true") do
    env = [
      {"JCODE_BUILDS_DIR", ctx.builds},
      {"JCODE_BUILD_CMD", build},
      {"JCODE_BUILT_BIN", ctx.built},
      {"JCODE_SUPERVISOR_INSTALL", "0"},
      {"POLIANKA_LOCAL_BASE", "off"},
      {"POLIANKA_ACTION_RESULT", ctx.verdict}
    ]

    System.cmd("bash", [@script, ctx.repo, ctx.sha], env: env, stderr_to_stdout: true)
  end

  # a jcode stand-in whose --version fails when the build it runs from is the version directory named by `broken`
  defp write_stub(path, broken) do
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/usr/bin/env bash
    if [ "$(basename "$(dirname "$(readlink -f "$0")")")" = "#{broken}" ]; then echo broken >&2; exit 3; fi
    echo jcode-stub
    """)

    File.chmod!(path, 0o755)
  end

  defp git!(repo, args) do
    {out, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
    String.trim(out)
  end
end
