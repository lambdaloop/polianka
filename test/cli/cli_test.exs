defmodule Polianka.CLITest do
  use ExUnit.Case, async: true
  alias Polianka.CLI

  defmodule Api do
    def ensure_manager(nil), do: {:ok, %{socket: "/tmp/pe-run/mgr.sock"}}
    def ensure_manager("bad"), do: {:error, :no_such_topic}
    def ensure_manager(t), do: {:ok, %{socket: "/tmp/pe-run/#{t}.sock"}}
    def socket_for("s1"), do: {:ok, "/tmp/pe-run/s1.sock"}
    def socket_for(_), do: {:error, "unknown session"}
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
    assert out == ~s(GOT ["topic", "my topic"]\n)
    File.rm_rf!(tmp)
  end
end
