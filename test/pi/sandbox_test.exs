defmodule Polianka.Pi.SandboxTest do
  use ExUnit.Case, async: true

  alias Polianka.Pi
  alias Polianka.Pi.Conn

  setup do
    t = Path.join(System.tmp_dir!(), "psb#{System.unique_integer([:positive])}")
    for d <- ~w(repo/w repo/data repo/dev home/.ssh home/.config/polianka home/.pi/agent run sessions), do: File.mkdir_p!(Path.join(t, d))
    on_exit(fn -> File.rm_rf(t) end)
    t = Polianka.Guard.Paths.os_realpath(t)
    inp = %{session: "pi_x", access: %{"write" => ["w"], "data_write" => ["data"]}, repo: "#{t}/repo", cwd: "#{t}/repo",
            private_tmp: "#{t}/ptmp", home: "#{t}/home", config_dir: "#{t}/home/.config/polianka", user_home: "#{t}/home",
            landlock: "/x/polianka-exec"}
    launch = %{cmd: "/usr/bin/node", args: ["host.mjs", "--session-dir", "#{t}/sessions"], sock: "#{t}/home/.config/polianka/edge.sock", sandbox: inp}
    %{t: t, inp: inp, launch: launch}
  end

  test "launch argv: bwrap, socket bound after the token mask, landlock, then the host argv", c do
    host = ["/usr/bin/node", "host.mjs", "--session-dir", "#{c.t}/sessions", "--session-id", "pi_x", "--sock", c.launch.sock]
    s = Pi.Sandbox.spec(c.launch, c.inp, host)
    [bw | _] = s.argv
    assert bw == "bwrap"
    {pre, ["--" | cmd]} = Enum.split_while(s.argv, &(&1 != "--"))
    # the host argv follows the Landlock prefix
    assert ["/x/polianka-exec" | _] = cmd
    assert Enum.take(cmd, -length(host)) == host
    assert ["--nodelete", "#{c.t}/repo/data"] in Enum.chunk_every(cmd, 2, 1)
    assert ["--rw", "#{c.t}/repo/w"] in Enum.chunk_every(cmd, 2, 1)
    # writable: W and the session dir; credentials and token dir masked; socket rebound after the mask
    pairs = Enum.chunk_every(pre, 3, 1)
    assert ["--bind", "#{c.t}/repo/w", "#{c.t}/repo/w"] in pairs
    assert ["--bind", "#{c.t}/sessions", "#{c.t}/sessions"] in pairs
    i_mask = Enum.find_index(pairs, &(&1 == ["--tmpfs", "#{c.t}/home/.config/polianka", "--tmpfs"] or match?(["--tmpfs", _, _], &1) and hd(tl(&1)) == "#{c.t}/home/.config/polianka"))
    i_sock = Enum.find_index(pairs, &(&1 == ["--bind", c.launch.sock, c.launch.sock]))
    assert i_mask && i_sock && i_sock > i_mask
    assert ["--tmpfs", "#{c.t}/home/.ssh"] in Enum.chunk_every(pre, 2, 1)
    assert "--die-with-parent" in pre
    assert ["--ro-bind", "#{c.t}/home/.pi/agent", "#{c.t}/home/.pi/agent"] in pairs or s.pi.agent_dir == "#{c.t}/home/.pi/agent"
    refute ["--bind", "#{c.t}/home/.pi/agent", "#{c.t}/home/.pi/agent"] in pairs
    assert ["--setenv", "POLIANKA_PI_SANDBOX", "1"] in pairs
    assert s.argv_sha == "sha256:" <> Base.encode16(:crypto.hash(:sha256, JSON.encode!(s.argv)), case: :lower)
  end

  test "wrap without :sandbox leaves the launch alone; with it, cmd is bwrap", c do
    assert {"/usr/bin/node", ["a"]} = Pi.Sandbox.wrap(Map.delete(c.launch, :sandbox), "pi_x", ["a"])
    {cmd, args} = Pi.Sandbox.wrap(c.launch, "pi_x", ["host.mjs", "--session-dir", "#{c.t}/sessions"])
    assert Path.basename(cmd) == "bwrap"
    assert List.last(args) == "#{c.t}/sessions"
  end

  test "welcome tools come from Polianka.Tools.specs (hub_run_approved shows up when defined)" do
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    id = "pi_tools#{System.unique_integer([:positive])}"
    {:ok, ^id} = Pi.start_topic(id: id, topic: "t", sup: sup, tool_fun: fn _, _, _ -> %{} end)
    tools = :sys.get_state(Conn.whereis(id)).tools
    assert tools == Polianka.Tools.specs(nil)
    if "hub_run_approved" in Polianka.Tools.Defs.names(),
      do: assert("hub_run_approved" in Enum.map(tools, & &1["name"]))
  end
end
