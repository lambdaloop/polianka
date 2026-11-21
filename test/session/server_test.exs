Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.ServerTest do
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Session.Server.Data
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  setup do
    id = "st-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-l2a-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api)
    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)
    {:ok, id: id, home: home, run: run, h: h, opts: [id: id, home: home, run: run, cwd: base, policy: %{}]}
  end

  defp wait(f, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    Stream.repeatedly(fn -> f.() end)
    |> Enum.find(fn v -> v || (Process.sleep(20); System.monotonic_time(:millisecond) > deadline) end)
    f.() || flunk("timed out")
  end

  defp status(id), do: (try do Server.info(id).status catch _, _ -> nil end)
  defp server_pid(id), do: GenServer.whereis(Server.via(id))
  defp state(home), do: File.read!(Path.join(home, "polianka-session.json")) |> JSON.decode!()

  test "connects, runs a turn, queues follow-ups while working", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    :ok = Server.subscribe(id)
    assert :ok = Server.send_message(id, "hold on")
    assert status(id) == :working
    # follow-up while working: queued, not sent
    assert :ok = Server.send_message(id, "second")
    assert Server.info(id).follow_ups == 1
    :ok = FakeHarness.release(h)
    wait(fn -> Server.info(id).turns == 2 end)
    assert status(id) == :idle
    sends = for %{"req" => "send_message", "content" => c} <- FakeHarness.frames(h), do: c
    assert sends == ["hold on", "second"]
    assert_received {:session_event, ^id, %{"ev" => "turn_done", "id" => "fake-1:turn_done:1"}}
  end

  test "owner token: 32 chars, persisted, sent with grace when the daemon supports it", %{id: id, h: h, home: home, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    [ct] = for %{"req" => "configure_tools"} = f <- FakeHarness.frames(h), do: f
    tok = ct["tools"]["owner_token"]
    assert byte_size(tok) == 32
    assert ct["tools"]["owner_grace_ms"] == 60_000
    assert tok == Server.owner_token(home)
    [hello | _] = for %{"req" => "hello"} = f <- FakeHarness.frames(h), do: f
    assert hello["continue_on_disconnect"] == true
  end

  test "daemon without owner token: legacy mobile client name, no owner fields", ctx do
    FakeHarness.stop(ctx.h)
    {:ok, h} = FakeHarness.start(Daemon.paths(ctx.run).api, caps: [])
    {:ok, _} = Supervisor.start(ctx.opts)
    wait(fn -> status(ctx.id) == :idle end)
    frames = FakeHarness.frames(h)
    clients = for %{"req" => "hello", "client" => c} <- frames, do: c
    assert List.last(clients) =~ "jcode-ios"
    [ct] = for %{"req" => "configure_tools"} = f <- frames, do: f
    refute Map.has_key?(ct["tools"], "owner_token")
    FakeHarness.stop(h)
  end

  test "socket loss restarts Conn+Server and reattaches the same jcode session", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    pid = server_pid(id)
    jsid = Server.info(id).jsid
    :ok = FakeHarness.drop_clients(h)
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :idle end)
    assert Server.info(id).jsid == jsid
    assert Enum.any?(FakeHarness.frames(h), &match?(%{"req" => "attach_session", "session_id" => ^jsid}, &1))
  end

  test "restart budget: errored after 5 restarts in 60 s, never escalates, resume leaves errored", %{id: id, opts: opts} do
    {:ok, sup} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    kills =
      for _ <- 1..7, reduce: 0 do
        n ->
          wait(fn -> status(id) in [:idle, :errored] end)
          if status(id) == :idle do
            pid = server_pid(id)
            Process.exit(pid, :kill)
            wait(fn -> server_pid(id) not in [nil, pid] and status(id) != nil end)
            n + 1
          else
            n
          end
      end
    # exactly 5 failures in 60 s: the 6th start parks errored (the old global budget tripped at the 7th)
    assert kills == 5
    wait(fn -> status(id) == :errored end)
    assert length(Polianka.Session.Budget.failures(id)) == 5
    assert Process.alive?(sup)
    assert Server.send_message(id, "x") == {:error, :errored}
    assert :ok = Server.resume(id)
    wait(fn -> status(id) == :idle end)
  end

  test "crash continuity: Server killed mid-turn, no lost or duplicated durable events", %{id: id, h: h, home: home, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    :ok = Server.send_message(id, "hold please")
    pid = server_pid(id)
    Process.exit(pid, :kill)
    # the turn keeps running in "jcode"; the new Server reattaches as working
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :working end)
    :ok = FakeHarness.release(h)
    wait(fn -> status(id) == :idle and Server.info(id).turns >= 1 end)
    # no store in this test: every durable event is still in the persisted outbox
    bodies = state(home)["outbox"] |> Map.values() |> Enum.map(&JSON.decode!/1)
    ids = Enum.map(bodies, & &1["id"])
    assert ids == Enum.uniq(ids)
    # message_accepted may have gone to the killed Server; text_done and
    # turn_done arrive after the reattach and must each appear exactly once
    kinds = Enum.map(bodies, & &1["ev"]) |> Enum.reject(&(&1 == "message_accepted")) |> Enum.sort()
    assert kinds == ~w(text_done turn_done)
  end

  test "a clean stop is not counted; a Conn crash takes the pair down once", %{id: id, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    conn = GenServer.whereis(Server.conn_name(id))
    pid = server_pid(id)
    Process.exit(conn, :boom)
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :idle end)
    assert length(Polianka.Session.Budget.failures(id)) == 1, "Conn crash + Server shutdown = one failure"
    :ok = Supervisor.stop(id)
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    assert Polianka.Session.Budget.failures(id) == [], "a fresh session starts with a fresh budget"
  end

  test "per-role heap caps" do
    assert Server.max_heap_words(:manager) > Server.max_heap_words(nil)
    assert Server.max_heap_words("worker") < Server.max_heap_words(nil)
  end

  test "outbox watermark advances over a contiguous prefix only" do
    assert Server.watermark(%{}, 7) == 7
    assert Server.watermark(%{3 => "c", 5 => "e"}, 5) == 2
  end

  test "code_change upgrades the v1 map state" do
    {:ok, :idle, %Data{id: "x", turns: 3}} = Server.code_change(1, :idle, %{id: "x", turns: 3, sock: nil}, [])
  end
end
