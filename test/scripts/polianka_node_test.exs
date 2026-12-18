defmodule Polianka.Scripts.PoliankaNodeTest do
  # bin/polianka-node refuses a topics dir on a network filesystem (two machines would share topic databases)
  use ExUnit.Case, async: true

  @node Path.expand("../../bin/polianka-node", __DIR__)

  # a stub `stat` that reports `fs` as the filesystem type, ahead of the real PATH
  defp stub_stat(dir, fs) do
    bin = Path.join(dir, "stub")
    File.mkdir_p!(bin)
    f = Path.join(bin, "stat")
    File.write!(f, "#!/bin/sh\necho #{fs}\n")
    File.chmod!(f, 0o755)
    bin <> ":" <> System.get_env("PATH")
  end

  defp node_start(dir, fs, extra \\ []) do
    env =
      [
        {"PATH", stub_stat(dir, fs)},
        {"POLIANKA_TOPICS_DIR", Path.join(dir, "topics")},
        {"POLIANKA_RELEASE", Path.join(dir, "no-release/bin/polianka")},
        {"POLIANKA_ALLOW_NETWORK_TOPICS", nil},
        {"POLIANKA_NODE_NO_SCOPE", "1"}
      ] ++ extra

    System.cmd(System.find_executable("bash"), [@node, "start", "t_test"], env: env, stderr_to_stdout: true)
  end

  @tag :tmp_dir
  test "start on an nfs topics dir exits 2 and says how to fix it", %{tmp_dir: dir} do
    {out, 2} = node_start(dir, "nfs")
    assert out =~ "on nfs (a network filesystem)"
    assert out =~ "POLIANKA_ALLOW_NETWORK_TOPICS=1"
    refute File.exists?(Path.join(dir, "topics/t_test"))
  end

  @tag :tmp_dir
  test "POLIANKA_ALLOW_NETWORK_TOPICS=1 passes the guard (and stops later, at the missing release)", %{tmp_dir: dir} do
    {out, code} = node_start(dir, "nfs", [{"POLIANKA_ALLOW_NETWORK_TOPICS", "1"}])
    assert code != 0
    refute out =~ "network filesystem"
    assert out =~ "no release at"
  end

  @tag :tmp_dir
  test "a local filesystem passes the guard", %{tmp_dir: dir} do
    {out, code} = node_start(dir, "ext2/ext3")
    assert code != 0
    refute out =~ "network filesystem"
    assert out =~ "no release at"
  end
end
