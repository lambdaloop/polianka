defmodule Polianka.Migrate.CLITest do
  use ExUnit.Case, async: false

  alias Polianka.Migrate.CLI

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-cl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{opts: [], dir: dir}
  end

  describe "refusal inside a topic" do
    for var <- ~w(POLIANKA_TOPIC POLIANKA_SESSION POLIANKA_JCODE_MANAGER_TOPIC JCODE_SESSION_ID) do
      test "#{var} in the environment refuses with exit 2", %{opts: opts} do
        assert {[text], 2} = CLI.run(["node-setup", "--dry-run"], %{unquote(var) => "x"}, opts)
        assert text == "polianka migrate: refused, run it from a plain shell, not from a topic"
        assert {[_], 2} = CLI.run(["node-setup"], %{unquote(var) => "x"}, opts)
      end
    end

    test "a jcode or polianka-node ancestor refuses, a plain chain does not", %{opts: opts, dir: dir} do
      proc = Path.join(dir, "proc")

      proc_entry = fn pid, ppid, cmd, env ->
        d = Path.join(proc, to_string(pid))
        File.mkdir_p!(d)
        File.write!(Path.join(d, "stat"), "#{pid} (x y) S #{ppid} 1 1 0")
        File.write!(Path.join(d, "cmdline"), cmd)
        if env, do: File.write!(Path.join(d, "environ"), env)
      end

      proc_entry.(300, 200, "bash\0", nil)
      proc_entry.(200, 100, "/home/u/.jcode/bin/jcode\0--resume\0", nil)
      proc_entry.(100, 1, "sshd\0", nil)
      proc_entry.(400, 150, "bash\0", nil)
      proc_entry.(150, 1, "sshd\0", "HOME=/h\0")
      proc_entry.(500, 450, "bash\0", nil)
      proc_entry.(450, 1, "tmux\0", "JCODE_SESSION_ID=abc\0")

      assert {[_], 2} = CLI.run(["node-setup"], %{}, [pid: 300, proc_root: proc] ++ opts)
      assert {[text], 2} = CLI.run(["frobnicate"], %{}, [pid: 400, proc_root: proc] ++ opts)
      assert text =~ "usage: polianka migrate"
      assert {[_], 2} = CLI.run(["node-setup"], %{}, [pid: 500, proc_root: proc] ++ opts)
    end
  end

  test "main prints the lines and the exit marker" do
    b64 = %{"argv" => ["frobnicate"], "env" => %{}, "pid" => nil} |> JSON.encode!() |> Base.encode64()
    out = ExUnit.CaptureIO.capture_io(fn -> CLI.main(b64) end)
    assert out =~ "@@exit 2"
  end

  test "node-setup --dry-run goes to NodeSetup and changes nothing", %{opts: opts, dir: dir} do
    setup = [
      topics_dir: Path.join(dir, "setup-topics"),
      host: "m1",
      url: "ws://127.0.0.1:1/ws/topic",
      runtime: [edge: "m1", home: "/h"],
      jcode_bin: "/bin/jcode",
      token_ok_fun: fn _, _ -> :error end,
      mint_fun: fn _, _ -> flunk("minted") end,
      enable_fun: fn -> flunk("enabled") end
    ]

    assert {[head | _], 0} = CLI.run(["node-setup", "--dry-run"], %{}, [node_setup: setup] ++ opts)
    assert head =~ "node-setup (dry run)"
    refute File.exists?(Path.join(dir, "setup-topics"))
  end

  test "an unknown command prints usage and exits 2", %{opts: opts} do
    assert {[text], 2} = CLI.run(["frobnicate"], %{}, opts)
    assert text =~ "usage: polianka migrate"
  end
end
