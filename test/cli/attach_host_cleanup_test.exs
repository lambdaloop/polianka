defmodule Polianka.CLI.AttachHostCleanupTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  defp script(path, body) do
    File.write!(path, "#!/usr/bin/env bash\n" <> body)
    File.chmod!(path, 0o755)
  end

  test "attach --host leaves no ssh forward behind when the client ends", %{tmp_dir: dir} do
    pidfile = Path.join(dir, "fwd.pid")
    # a unix socket path is limited to ~108 bytes: the test dir is too deep for it
    sock_dir = Path.join(System.tmp_dir!(), "pe-attach-#{System.unique_integer([:positive])}")
    File.mkdir_p!(sock_dir)
    on_exit(fn -> File.rm_rf(sock_dir) end)

    script(Path.join(dir, "ssh"), """
    if [[ "$1" == -N ]]; then
      while [[ "$1" != -L ]]; do shift; done
      echo $$ >#{pidfile}
      exec python3 -c 'import socket,sys,time;s=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1].split(":")[0]);time.sleep(60)' "$2"
    fi
    echo /remote.sock
    """)

    script(Path.join(dir, "jcode"), "exit 0\n")
    script(Path.join(dir, "release"), "exit 0\n")

    env = [
      {"PATH", dir <> ":" <> System.get_env("PATH")},
      {"POLIANKA_RELEASE", Path.join(dir, "release")},
      {"RELEASE_COOKIE", "c"},
      {"PE_JCODE_BIN", Path.join(dir, "jcode")},
      {"XDG_RUNTIME_DIR", sock_dir}
    ]

    assert {_, 0} = System.cmd(Path.expand("bin/polianka"), ["attach", "s1", "--host", "h"], env: env)
    pid = pidfile |> File.read!() |> String.trim()
    # the forward is killed on the way out (kill is asynchronous: allow a moment)
    Polianka.TestWait.until(fn -> not File.exists?("/proc/" <> pid) end, 3000)
    assert Path.wildcard(Path.join(sock_dir, "polianka-attach-*.sock")) == []
  end
end
