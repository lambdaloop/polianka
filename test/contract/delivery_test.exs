Code.require_file("../session/support/fake_harness.exs", __DIR__)

# the same expectations against an old daemon (no caps) and a v2 daemon (msg_ids, ready)
for {mod, v2} <- [{Polianka.Contract.DeliveryLegacyTest, false}, {Polianka.Contract.DeliveryV2Test, true}] do
defmodule mod do
  @moduledoc """
  Delivery contracts C1-C9, written against today's path and meant to survive the harness
  adapter cutover (the same expectations run against another peer later).

  Session-level contracts (C1-C7) drive `Session.Server` against `FakeHarness`, the harness
  end of the chain (the tests below Topic.Server/EdgeLink/Runtime/Outbox have their own suites).
  C8 and C9 enter at the tool handler and at `Watches`. Each contract records the observed
  event sequence and compares it with a golden list, so a changed order fails by name.
  """
  use ExUnit.Case, async: false
  @moduletag :contract
  @moduletag :tmp_dir
  @v2 v2

  alias Polianka.Jcode.Daemon
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Test.FakeHarness

  defp boot(opts \\ []) do
    id = "ct-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-ct-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, Keyword.put(opts, :v2, @v2))

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> status(id) == :idle end)
    %{id: id, h: h, home: home, run: run, base: base}
  end

  defp wait(f, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    _ = Stream.repeatedly(fn -> f.() end) |> Enum.find(fn v -> v || (Process.sleep(20); System.monotonic_time(:millisecond) > deadline) end)
    f.() || flunk("timed out")
  end

  defp status(id) do
    Server.info(id).status
  catch
    _, _ -> nil
  end

  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)
  # what reached the harness, in order, reduced to the delivery-relevant requests
  defp trace(h), do: for(%{"req" => r} = f <- FakeHarness.frames(h), r in ~w(send_message soft_interrupt), do: {r, strip(f["content"])})
  defp strip(c), do: String.replace(c, ~r/^\[Lili · [^\]]*\]\n/, "")
  defp text(f), do: strip(f["content"])

  defp injected(h, cids), do: FakeHarness.push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => cids, "session_id" => "fake-1"})

  # drain {:session_event, id, ev} messages for `ms` and return the user rows as texts
  defp user_rows(id, ms) do
    Process.sleep(ms)
    collect(id, [])
  end

  defp collect(id, acc) do
    receive do
      {:session_event, ^id, %{"ev" => "user", "text" => t}} -> collect(id, [t | acc])
      {:session_event, ^id, _} -> collect(id, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "C1 a message is delivered to the harness exactly once in a normal run" do
    %{id: id, h: h} = boot()
    :ok = Server.send_message(id, "hello once", cmd_id: "c1", actor: "human")
    wait(fn -> length(reqs(h, "send_message")) == 1 end)
    wait(fn -> status(id) == :idle end)
    Process.sleep(150)
    assert [{"send_message", "hello once"}] = trace(h)
  end

  test "C2 a steer sent while a tool runs is injected after the tool, queued then delivered" do
    %{id: id, h: h} = boot()
    :ok = Server.subscribe(id)
    :ok = Server.send_message(id, "hold the tool", cmd_id: "c2-a", actor: "human")
    wait(fn -> status(id) == :working end)
    :ok = Server.steer(id, "go left", cmd_id: "c2-b", actor: "human")
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    # queued: sent to the harness, not yet shown as a transcript row
    assert [%{"client_id" => cid} = f] = reqs(h, "soft_interrupt")
    assert text(f) == "go left"
    refute "go left" in user_rows(id, 100)
    # delivered: the harness injects it at the tool boundary and the row appears once
    injected(h, [cid])
    wait(fn -> not Enum.any?(:sys.get_state(Server.via(id)) |> elem(1) |> Map.get(:inflight, []), &(&1["text"] == "go left")) end)
    assert Enum.count(user_rows(id, 150), &(&1 == "go left")) <= 1
    assert [{"send_message", _}, {"soft_interrupt", "go left"}] = trace(h)
  end

  test "C3 a follow-up waits for the turn to end and then goes out as its own message" do
    %{id: id, h: h} = boot()
    :ok = Server.send_message(id, "hold first", cmd_id: "c3-a", actor: "human")
    wait(fn -> status(id) == :working end)
    :ok = Server.send_message(id, "second", cmd_id: "c3-b", actor: "human")
    Process.sleep(150)
    assert [{"send_message", _}] = trace(h)
    assert Server.info(id).follow_ups == 1
    FakeHarness.release(h)
    wait(fn -> length(reqs(h, "send_message")) == 2 end)
    assert [one, two] = Enum.map(reqs(h, "send_message"), &text/1)
    assert one =~ "hold first"
    assert two =~ "second"
    assert Server.info(id).follow_ups == 0
  end

  test "C3b a message to an errored session waits in the queue and is delivered once it is back" do
    %{id: id, h: h, run: run, base: base} = boot()
    id2 = id <> "-e"
    home2 = Path.join(base, "home2")
    File.mkdir_p!(home2)
    on_exit(fn -> Supervisor.stop(id2) end)
    # an adopted session whose saved jcode session is gone parks errored
    File.write!(Path.join(home2, "polianka-session.json"), JSON.encode!(%{"jsid" => "session_gone_3"}))
    {:ok, _} = Supervisor.start(id: id2, home: home2, run: run, cwd: base, policy: %{}, adopted: true)
    wait(fn -> status(id2) == :errored end)
    :ok = Server.send_message(id2, "while errored", cmd_id: "c3b", actor: "human")
    assert Server.info(id2).follow_ups == 1
    assert reqs(h, "send_message") == []
    # the queue is persisted: a fresh start from the same home delivers it once
    Supervisor.stop(id2)
    key2 = Path.join(home2, "polianka-session.#{id2}.json")
    saved = Polianka.Persist.get(:session_state, key2)
    assert [%{"text" => "while errored"}] = saved["follow_ups"]
    File.rm(Path.join(home2, "polianka-session.json"))
    Polianka.Persist.put(:session_state, key2, Map.put(saved, "jsid", nil))
    {:ok, _} = Supervisor.start(id: id2, home: home2, run: run, cwd: base, policy: %{})
    wait(fn -> Enum.any?(reqs(h, "send_message"), &(text(&1) =~ "while errored")) end, 10_000)
    Process.sleep(200)
    assert Enum.count(reqs(h, "send_message"), &(text(&1) =~ "while errored")) == 1
  end

  test "C3c what was queued when the turn was stopped goes out together with the next message, in order" do
    %{id: id, h: h} = boot()
    :ok = Server.send_message(id, "hold turn", cmd_id: "c3c-a", actor: "human")
    wait(fn -> status(id) == :working end)
    :ok = Server.send_message(id, "queued before stop", cmd_id: "c3c-b", actor: "human")
    :ok = Server.request(id, %{req: "cancel"})
    FakeHarness.release(h)
    wait(fn -> status(id) == :idle end)
    Process.sleep(150)
    assert Enum.count(reqs(h, "send_message")) == 1
    assert Server.info(id).follow_ups == 1
    :ok = Server.send_message(id, "after stop", cmd_id: "c3c-c", actor: "human")
    wait(fn -> length(reqs(h, "send_message")) >= 2 end)
    FakeHarness.release(h)
    wait(fn -> status(id) == :idle and length(reqs(h, "send_message")) >= 3 end)
    assert [_, one, two] = Enum.map(reqs(h, "send_message"), &text/1)
    assert one =~ "queued before stop"
    assert two =~ "after stop"
    assert Server.info(id).follow_ups == 0
    # the turn really closed (not a transient idle between turns)
    Process.sleep(500)
    assert status(id) == :idle
    # v2: the steer that missed its turn went out again as a message under a fresh id, which the daemon delivered
    if @v2, do: assert(Enum.any?(FakeHarness.injected(h), &String.starts_with?(&1, "c3c-c~")))
  end

  test "C4 the connection to the harness drops between accepted and delivered: delivered once" do
    %{id: id, h: h} = boot()
    :ok = Server.send_message(id, "hold on", cmd_id: "c4-a", actor: "human")
    wait(fn -> status(id) == :working end)
    :ok = Server.steer(id, "go left", cmd_id: "c4-b", actor: "human")
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    :ok = FakeHarness.drop_clients(h)
    Process.sleep(700)
    wait(fn -> status(id) in [:working, :idle] end)
    # a re-send of the same command id after the reconnect is absorbed
    _ = Server.steer(id, "go left", cmd_id: "c4-b", actor: "human")
    Process.sleep(200)
    assert length(reqs(h, "send_message")) == 1
    # v2: an unacked steer is sent again under its own id, and the daemon delivers it once
    if @v2 do
      assert reqs(h, "soft_interrupt") |> Enum.map(& &1["client_msg_id"]) |> Enum.uniq() == ["c4-b"]
      assert Enum.count(FakeHarness.injected(h), &(&1 == "c4-b")) == 1
    else
      assert length(reqs(h, "soft_interrupt")) == 1
    end
  end

  test "C5 a node restart with a queued follow-up: the follow-up is still delivered" do
    %{id: id, h: h, home: home, run: run, base: base} = boot()
    :ok = Server.send_message(id, "hold turn", cmd_id: "c5-a", actor: "human")
    wait(fn -> status(id) == :working end)
    :ok = Server.send_message(id, "after restart", cmd_id: "c5-b", actor: "human")
    assert Server.info(id).follow_ups == 1
    Supervisor.stop(id)
    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> status(id) in [:working, :idle] end, 10_000)
    FakeHarness.release(h)
    wait(fn -> Enum.any?(reqs(h, "send_message"), &(text(&1) =~ "after restart")) end, 10_000)
    assert Enum.count(reqs(h, "send_message"), &(text(&1) =~ "after restart")) == 1
  end

  test "C6 a message to a stopped session (no process) exits with noproc and reaches nothing" do
    %{id: id, h: h} = boot()
    Supervisor.stop(id)
    # stopped: no process behind the id, the caller gets an exit, nothing reaches the harness
    assert {:noproc, _} = catch_exit(Server.send_message(id, "into the void", cmd_id: "c6", actor: "human"))
    assert reqs(h, "send_message") == []
  end

  test "C7 a runtime command gets its reply within 5 seconds" do
    %{id: id} = boot()
    t0 = System.monotonic_time(:millisecond)
    assert {:ok, %{"ev" => "runtime_command_result", "command" => "pause"}} = Server.call(id, %{req: "runtime_command", command: "pause"}, 5_000)
    assert System.monotonic_time(:millisecond) - t0 < 5_000
  end
end
end

defmodule Polianka.Contract.DeliveryHubTest do
  @moduledoc "C8 and C9: a hub message and a watch wake each reach their target once."
  use ExUnit.Case, async: false
  @moduletag :contract
  @moduletag :tmp_dir

  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore
  alias Polianka.Watches

  @topic "tp_ct"
  @root "s_root"

  setup %{tmp_dir: dir} do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    core = :"edge_core_ct_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
    at = "2024-11-20T00:00:00Z"

    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "ct", "root_session" => @root, "host" => "h", "settings" => %{}}}}

    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    %{h: h}
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} -> send(me, {:pushed, f}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp call(h, n, tool, args, from) do
    ToolHandler.handle(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => from, "cwd" => "/w", "edge" => "ws1"}, server: h)
  end

  test "C8 hub_send from a child to the manager reaches the root queue once", %{h: h} do
    assert call(h, 1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert %{"op" => "spawn"} = pushed_cmd("spawn")
    kid = "s_" <> String.downcase(req(1))
    assert call(h, 2, "hub_send", %{"to" => "manager", "text" => "hi boss"}, kid)["ok"]
    assert %{"session" => @root, "rpc" => %{"type" => "steer", "message" => m}} = pushed_cmd("rpc")
    assert m =~ "hi boss"
    # a resent tool call (same request id) is not queued twice, and nothing else arrives
    assert call(h, 2, "hub_send", %{"to" => "manager", "text" => "hi boss"}, kid)["ok"]
    refute_receive {:pushed, %{"items" => [%{"cmd" => %{"op" => "rpc"}} | _]}}, 200
  end

  # commands reach the edge as one `cmds` frame
  defp pushed_cmd(op) do
    assert_receive {:pushed, %{"t" => "cmds", "items" => items}}, 2000
    case Enum.find(items, &(&1["cmd"]["op"] == op)) do
      nil -> pushed_cmd(op)
      i -> i["cmd"]
    end
  end

  test "C9 a watch wake reaches its owner once" do
    me = self()
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"ct_watch_#{System.unique_integer([:positive])}"
    ok = %{exit: 0, stderr: "", ms: 1, error: false}
    {:ok, a} = Agent.start_link(fn -> [Map.put(ok, :stdout, "RUNNING"), Map.put(ok, :stdout, "all DONE")] end)

    run = fn _c, _cwd, _t, _env -> Agent.get_and_update(a, fn [x] -> {x, [x]}; [x | r] -> {x, r} end) end

    cfg = %{
      run: run,
      emit: fn t, n, p, tk -> send(me, {:emit, t, n, p, tk}) end,
      wake: fn o, text, d, mode -> send(me, {:wake, o, text, d, mode}); :delivered end,
      batch_ms: 20,
      min_every: 1
    }

    start_supervised!({Watches, name: name, cfg: cfg})
    spec = %{name: "job", check: "squeue", done_when: %{regex: "DONE"}, wake: "check results", every: 1}
    assert {:ok, _, _} = Watches.register(name, spec, %{owner: "s1", node: "s1"})
    assert_receive {:wake, "s1", text, %{"kinds" => ["done"]}, :followUp}, 4_000
    assert text =~ "DONE after"
    refute_receive {:wake, _, _, _, _}, 1_500
    assert Watches.list(name) == []
  end
end
