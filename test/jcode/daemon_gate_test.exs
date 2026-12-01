defmodule Polianka.Jcode.DaemonGateTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.{Daemon, LaunchGate}
  alias Polianka.Sandbox.Session, as: SbSession
  alias Polianka.TestWait

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-dgt-#{System.unique_integer([:positive])}")
    for d <- ~w(run repo/w home uhome), do: File.mkdir_p!(Path.join(dir, d))
    run = Path.join(dir, "run")
    on_exit(fn -> Daemon.kill_procs(run, "KILL") && File.rm_rf(dir) end)
    gate = :"dgate_#{System.unique_integer([:positive])}"
    {:ok, _} = LaunchGate.start_link(name: gate, slots: 1)
    {:ok, dir: dir, run: run, gate: gate}
  end

  # fake jcode: takes 0.6 s before its socket answers
  defp slow_bin(dir) do
    bin = Path.join(dir, "fake-jcode")

    File.write!(bin, """
    #!/bin/sh
    sleep 0.6
    exec python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' "$4"
    """)

    File.chmod!(bin, 0o755)
    bin
  end

  defp sb(dir) do
    SbSession.input(
      id: "s1",
      access: %{"write" => ["w"]},
      repo: Path.join(dir, "repo"),
      cwd: Path.join(dir, "repo"),
      home: Path.join(dir, "home"),
      run: Path.join(dir, "run"),
      user_home: Path.join(dir, "uhome"),
      landlock: nil
    )
  end

  test "the slot is released once the process is spawned, not when its socket answers", %{
    dir: dir,
    run: run,
    gate: gate
  } do
    bin = slow_bin(dir)
    task = Task.async(fn -> Daemon.ensure(run: run, home: run, jcode_bin: bin, launch_gate: gate) end)

    TestWait.until(fn ->
      File.exists?(Daemon.paths(run).pid) and Daemon.probe(run) == :down and LaunchGate.state(gate).held == 0
    end)

    assert {:ok, :launched} = Task.await(task, 30_000)
  end

  test "the sandbox spec is built before a launch slot is taken", %{dir: dir, run: run, gate: gate} do
    me = self()

    holder =
      spawn(fn ->
        LaunchGate.run(
          fn ->
            send(me, :held)
            receive(do: (:go -> :ok))
          end,
          gate
        )
      end)

    assert_receive :held, 1_000

    task =
      Task.async(fn ->
        Daemon.launch(run: run, home: run, jcode_bin: slow_bin(dir), sandbox: sb(dir), launch_gate: gate)
      end)

    TestWait.until(fn -> LaunchGate.state(gate).queued == 1 end)
    assert File.exists?(Path.join(run, "sandbox.json"))
    send(holder, :go)
    # the sandbox may not nest in every test environment: only the order of spec and slot is asserted
    Task.await(task, 30_000)
  end

  test "a launch that gets no slot in time is {:error, :launch_busy} and spawns nothing", %{
    dir: dir,
    run: run,
    gate: gate
  } do
    me = self()

    holder =
      spawn(fn ->
        LaunchGate.run(
          fn ->
            send(me, :held)
            receive(do: (:go -> :ok))
          end,
          gate
        )
      end)

    assert_receive :held, 1_000

    assert Daemon.launch(run: run, home: run, jcode_bin: slow_bin(dir), launch_gate: gate, gate_timeout_ms: 100) ==
             {:error, :launch_busy}

    refute File.exists?(Daemon.paths(run).pid)
    assert %{held: 1, queued: 0} = LaunchGate.state(gate)
    send(holder, :go)
  end
end
