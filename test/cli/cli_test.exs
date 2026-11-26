defmodule Polianka.CLITest do
  use ExUnit.Case, async: true
  alias Polianka.CLI

  defmodule Api do
    def ensure_manager(nil), do: {:ok, %{socket: "/tmp/pe-run/mgr.sock"}}
    def ensure_manager("bad"), do: {:error, :no_such_topic}
    def ensure_manager(t), do: {:ok, %{socket: "/tmp/pe-run/#{t}.sock"}}
    def socket_for("s1"), do: {:ok, "/tmp/pe-run/s1.sock"}
    def socket_for(_), do: {:error, "unknown session"}
    def create_topic(name, host: h), do: {:ok, %{topic: "t-" <> name, manager: "s_m", host: h}}
    def list_topics, do: [%{id: "t_1", title: "Edge link", state: "working"}]
  end

  test "topic starts or resumes the manager and execs jcode on its socket" do
    assert {:exec, [_, "--socket", "/tmp/pe-run/mgr.sock"]} = CLI.run(["topic"], Api)
    assert {:exec, [_, "--socket", "/tmp/pe-run/x.sock"]} = CLI.run(["topic", "x"], Api)
    assert {:error, "polianka: :no_such_topic"} = CLI.run(["topic", "bad"], Api)
  end

  test "attach, socket, topics, usage" do
    assert {:exec, [_, "--socket", "/tmp/pe-run/s1.sock"]} = CLI.run(["attach", "s1"], Api)
    assert {:error, "polianka: unknown session"} = CLI.run(["attach", "s9"], Api)
    assert {:print, "/tmp/pe-run/s1.sock"} = CLI.run(["socket", "s1"], Api)
    assert {:print, "t_1\tworking\tEdge link"} = CLI.run(["topics"], Api)
    assert {:error, "usage:" <> _} = CLI.run(["nope"], Api)
    assert {:error, "polianka: the edge has no session service yet"} = CLI.run(["topics"], NoSuchModule)
  end

  test "topic new creates a native topic on the given or default edge" do
    assert {:print, "created topic t-my thing on e9 (manager s_m)" <> _} =
             CLI.run(["topic", "new", "my", "--host", "e9", "thing"], Api)

    assert {:print, "created topic t-x on " <> _} = CLI.run(["topic", "new", "x"], Api)
    assert {:error, "usage:" <> _} = CLI.run(["topic", "new"], Api)
  end

  test "reply format and the shell wrapper act on it" do
    assert CLI.format({:exec, ["jcode", "--socket", "/s"]}) == "exec\njcode\n--socket\n/s\n"
    tmp = Path.join(System.tmp_dir!(), "pe-cli-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    fake = Path.join(tmp, "rel")
    # fake release: decode the rpc argument and answer like the node would
    File.write!(fake, """
    #!/usr/bin/env bash
    b64=$(printf '%s' "$2" | sed -E 's/.*rpc\\("(.*)"\\)/\\1/')
    args=$(printf '%s' "$b64" | base64 -d)
    printf 'exec\\necho\\nGOT\\n%s\\n' "$args"
    """)

    File.chmod!(fake, 0o755)
    bin = Path.expand("bin/polianka")
    {out, 0} = System.cmd(bin, ["topic", "my topic"], env: [{"POLIANKA_RELEASE", fake}])
    assert out =~ ~s("argv": ["topic", "my topic"])
    assert out =~ ~s("cwd": )
    # coded errors (pi-hub exit codes) become the wrapper's exit status
    File.write!(fake, "#!/usr/bin/env bash\nprintf 'error 3\\nno such ask\\n'\n")
    {err, 3} = System.cmd(bin, ["hub", "answer", "x"], env: [{"POLIANKA_RELEASE", fake}], stderr_to_stdout: true)
    assert err =~ "no such ask"
    assert CLI.format({:error, "m", 2}) == "error 2\nm\n"
    File.rm_rf(tmp)
  end
end
