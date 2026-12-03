defmodule Polianka.CLI.LauncherRpcFlagsTest do
  # bin/polianka runs its rpc client on one scheduler; the command it execs keeps the caller's ERL_FLAGS.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  @flags "+S 1:1 +A 0 +sbwt none +sbwtdcpu none +sbwtdio none"

  test "the rpc client gets the scheduler flags, the exec'd command does not", %{tmp_dir: tmp} do
    seen = Path.join(tmp, "rpc_erl_flags")
    fake = Path.join(tmp, "rel")

    File.write!(fake, """
    #!/usr/bin/env bash
    if [ "$1" = rpc ]; then
      printf '%s' "${ERL_FLAGS-unset}" > "#{seen}"
      printf 'exec\\nsh\\n-c\\necho "${ERL_FLAGS-unset}"\\n'
    fi
    """)

    File.chmod!(fake, 0o755)
    bin = Path.expand("bin/polianka")
    home = Path.join(tmp, "home")
    File.mkdir_p!(home)

    env = [{"POLIANKA_RELEASE", fake}, {"HOME", home}, {"RELEASE_COOKIE", "test"}]

    {out, 0} = System.cmd(bin, ["topic", "list"], env: [{"ERL_FLAGS", nil} | env])
    assert File.read!(seen) == @flags
    assert String.trim(out) == "unset"

    {out, 0} = System.cmd(bin, ["topic", "list"], env: [{"ERL_FLAGS", "+sbwt short"} | env])
    assert File.read!(seen) == "+sbwt short " <> @flags
    assert String.trim(out) == "+sbwt short"
  end
end
