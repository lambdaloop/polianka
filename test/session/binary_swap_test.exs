Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.BinarySwapTest do
  @moduledoc """
  §8: a new jcode binary replaces a session's daemon only while the session
  is idle with no background task, then the session reattaches by jsid and
  configures its tools again.

  Stub daemon: the "jcode binary" is a script that, run as `api-bridge
  --api-socket PATH`, records which version launched and relays PATH to an
  in-test FakeHarness. The harness outlives the relay (like jcode's session
  store outlives a daemon), so the jsid survives the swap.
  """
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  @relay ~S"""
  import os, socket, sys, threading
  api, target = sys.argv[1], sys.argv[2]
  s = socket.socket(socket.AF_UNIX); s.bind(api); s.listen(8)
  def pump(a, b):
      try:
          while True:
              d = a.recv(65536)
              if not d: break
              b.sendall(d)
      except OSError: pass
      for x in (a, b):
          try: x.shutdown(socket.SHUT_RDWR)
          except OSError: pass
  while True:
      c, _ = s.accept()
      u = socket.socket(socket.AF_UNIX); u.connect(target)
      threading.Thread(target=pump, args=(c, u), daemon=True).start()
      threading.Thread(target=pump, args=(u, c), daemon=True).start()
  """

  setup do
    id = "bs-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-bs-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    hsock = Path.join(base, "harness.sock")
    {:ok, h} = FakeHarness.start(hsock)
    File.write!(Path.join(base, "relay.py"), @relay)
    v1 = fake_bin(base, "v1", hsock)
    v2 = fake_bin(base, "v2", hsock)
    link = Path.join(base, "jcode")
    File.ln_s!(v1, link)

    on_exit(fn ->
      Application.delete_env(:polianka, :jcode_bin)
      Supervisor.stop(id)
      Daemon.reap(run)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    opts = [id: id, home: home, run: run, cwd: base, policy: %{}, jcode_bin: link, bin_check_ms: 100]
    {:ok, id: id, h: h, base: base, run: run, v1: v1, v2: v2, link: link, opts: opts}
  end

  defp fake_bin(base, name, hsock) do
    bin = Path.join(base, "jcode-#{name}")

    File.write!(bin, """
    #!/bin/sh
    echo #{name} >> #{base}/launches
    exec python3 #{base}/relay.py "$4" #{hsock}
    """)

    File.chmod!(bin, 0o755)
    bin
  end

  defp repoint(link, to) do
    tmp = link <> ".new"
    File.ln_s!(to, tmp)
    File.rename!(tmp, link)
  end

  defp launches(base),
    do:
      (case File.read(Path.join(base, "launches")) do
         {:ok, s} -> String.split(s)
         _ -> []
       end)

  defp wait(f, ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> f.() end)
    |> Enum.find(fn v ->
      v ||
        (
          Process.sleep(20)
          System.monotonic_time(:millisecond) > deadline
        )
    end)

    f.() || flunk("timed out")
  end

  defp info(id),
    do:
      (try do
         Server.info(id)
       catch
         _, _ -> %{status: nil, swaps: nil}
       end)

  defp server_pid(id), do: GenServer.whereis(Server.via(id))

  defp jcode(id, ev) do
    {:ok, f} = Polianka.Boundary.JcodeFrame.parse(ev)
    send(server_pid(id), {:jcode, self(), f})
  end

  defp count(h, req), do: Enum.count(FakeHarness.frames(h), &(&1["req"] == req))

  test "idle session swaps to the repointed symlink, keeps jsid and tools, no restart", c do
    {:ok, _} = Supervisor.start(c.opts)
    wait(fn -> info(c.id).status == :idle end)
    %{jsid: jsid} = info(c.id)
    pid = server_pid(c.id)
    conn = GenServer.whereis(Server.conn_name(c.id))
    assert launches(c.base) == ["v1"]
    assert count(c.h, "configure_tools") == 1

    repoint(c.link, c.v2)
    wait(fn -> info(c.id).swaps == 1 and info(c.id).status == :idle end)
    i = info(c.id)
    assert i.jsid == jsid
    assert launches(c.base) == ["v1", "v2"]
    assert Daemon.launched_bin_id(c.run) == Daemon.bin_id(c.v2)
    assert Enum.any?(FakeHarness.frames(c.h), &match?(%{"req" => "attach_session", "session_id" => ^jsid}, &1))
    assert count(c.h, "configure_tools") == 2, "tools configured again on the new daemon"
    assert server_pid(c.id) == pid and GenServer.whereis(Server.conn_name(c.id)) == conn
    assert Polianka.Session.Budget.failures(c.id) == []
    # and the new daemon serves turns
    assert :ok = Server.send_message(c.id, "hi")
    wait(fn -> info(c.id).turns == 1 end)
    # no further swaps once current
    Process.sleep(300)
    assert info(c.id).swaps == 1
  end

  test "config :polianka, :jcode_bin wins over the session's own path", c do
    {:ok, _} = Supervisor.start(c.opts)
    wait(fn -> info(c.id).status == :idle end)
    Application.put_env(:polianka, :jcode_bin, c.v2)
    Server.check_binary(c.id)
    wait(fn -> info(c.id).swaps == 1 and info(c.id).status == :idle end)
    assert launches(c.base) == ["v1", "v2"]
  end

  test "never mid-turn: the swap waits for turn_done", c do
    {:ok, _} = Supervisor.start(c.opts)
    wait(fn -> info(c.id).status == :idle end)
    :ok = Server.send_message(c.id, "hold on")
    assert info(c.id).status == :working
    repoint(c.link, c.v2)
    Server.check_binary(c.id)
    Process.sleep(400)
    assert info(c.id).swaps == 0 and launches(c.base) == ["v1"]
    :ok = FakeHarness.release(c.h)
    wait(fn -> info(c.id).swaps == 1 and info(c.id).status == :idle end)
    assert info(c.id).turns == 1
    assert launches(c.base) == ["v1", "v2"]
  end

  test "not while headless swarm workers run in this daemon (reaping would kill them)", c do
    {:ok, _} = Supervisor.start(c.opts)
    wait(fn -> info(c.id).status == :idle end)
    jsid = info(c.id).jsid
    dir = Path.join([c.opts[:home], "state", "swarm"])
    File.mkdir_p!(dir)

    snap = fn st ->
      File.write!(
        Path.join(dir, "session_#{jsid}.json"),
        JSON.encode!(%{
          "updated_at_unix_ms" => 1,
          "members" => [
            %{"session_id" => jsid, "status" => "ready"},
            %{"session_id" => "session_w1", "status" => st, "is_headless" => true}
          ]
        })
      )
    end

    snap.("running")
    repoint(c.link, c.v2)
    Server.check_binary(c.id)
    Process.sleep(400)
    assert info(c.id).swaps == 0 and launches(c.base) == ["v1"]
    snap.("completed")
    Server.check_binary(c.id)
    wait(fn -> info(c.id).swaps == 1 and info(c.id).status == :idle end)
    assert launches(c.base) == ["v1", "v2"]
  end

  test "not while a background task runs: the swap waits for it to finish", c do
    {:ok, _} = Supervisor.start(c.opts)
    wait(fn -> info(c.id).status == :idle end)

    jcode(c.id, %{
      "ev" => "background_progress",
      "task_id" => "bg7",
      "label" => "bash",
      "summary" => "started",
      "done" => false
    })

    wait(fn -> info(c.id).background == ["bg7"] end)
    repoint(c.link, c.v2)
    Process.sleep(400)
    assert info(c.id).swaps == 0 and info(c.id).status == :idle

    jcode(c.id, %{
      "ev" => "background_progress",
      "task_id" => "bg7",
      "label" => "bash",
      "summary" => "done",
      "done" => true
    })

    wait(fn -> info(c.id).swaps == 1 and info(c.id).status == :idle end)
    assert info(c.id).background == []
  end

  test "a wake naming the task also clears it", c do
    {:ok, _} = Supervisor.start(c.opts)
    wait(fn -> info(c.id).status == :idle end)
    jcode(c.id, %{"ev" => "background_progress", "task_id" => "bg9", "summary" => "started", "done" => false})
    wait(fn -> info(c.id).background == ["bg9"] end)

    jcode(c.id, %{
      "ev" => "wake_requested",
      "reason" => "background",
      "notification" => "**Background task** `bg9` · completed"
    })

    wait(fn -> info(c.id).background == [] end)
  end

  test "background_progress without done (jcode's started frame) tracks the task, named by label", c do
    {:ok, _} = Supervisor.start(c.opts)
    wait(fn -> info(c.id).status == :idle end)
    pid = GenServer.whereis(Polianka.Session.Server.via(c.id))
    jcode(c.id, %{"ev" => "background_progress", "task_id" => "bgx", "label" => "sleep 60;", "summary" => "started"})
    wait(fn -> info(c.id).background == ["bgx"] end)
    assert GenServer.whereis(Polianka.Session.Server.via(c.id)) == pid
    saved = Polianka.Persist.get(:session_state, Path.join(c.opts[:home], "polianka-session.#{c.id}.json"))
    assert saved["bg_names"] == %{"bgx" => "sleep 60;"}
    assert Polianka.Session.Server.lost_bg(saved) == ["sleep 60;"]
  end

  test "unknown launch record (older daemon) is never replaced on a guess", c do
    refute Daemon.stale_bin?(c.run, c.v2)
    File.write!(Daemon.paths(c.run).bin, Daemon.bin_id(c.v1))
    refute Daemon.stale_bin?(c.run, c.link)
    assert Daemon.stale_bin?(c.run, c.v2)
    refute Daemon.stale_bin?(c.run, Path.join(c.base, "missing"))
  end
end
