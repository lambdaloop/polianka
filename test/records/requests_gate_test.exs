defmodule Polianka.Records.Requests.GateTest do
  @moduledoc """
  Shared-edits entry E: a `spawn` or `handoff` command from outside the runner is written as a request and the
  topic's runner applies it; the runner's own marked command, other ops and a records fault run the command
  directly.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import ExUnit.CaptureLog
  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.Requests.{Gate, Handoff, Spawn}
  alias Polianka.Records.Store
  alias Polianka.TopicNode.Link

  @t "t1"

  defmodule FakeWorld do
    @moduledoc false
    defp tell(msg), do: send(:persistent_term.get({__MODULE__, :pid}), msg)
    def live?(_d), do: false
    def attached?(d), do: d["session"] != "s-detached"
    def busy?(_d), do: false

    def start(d) do
      tell({:started, d})
      {:ok, %{"session" => d["session"]}}
    end

    def handoff(d) do
      tell({:handoff, d})
      {:ok, %{"session" => d["session"], "handoff" => d["when"]}}
    end
  end

  setup do
    :persistent_term.put({FakeWorld, :pid}, self())
    store = start_store(:event_store)

    for {mod, kind} <- [{Spawn, "spawn"}, {Handoff, "handoff"}] do
      start_runner(store, reconciler: mod, kinds: [kind], state: %{store: store, fx: FakeWorld}, owner: "node:" <> @t)
    end

    {:ok, store: store}
  end

  defp old(cmd) do
    send(self(), {:old, cmd})
    %{"accepted" => true, "old" => true}
  end

  defp gate(cmd, s), do: Gate.handle(cmd, &old/1, store: s, topic: @t)
  defp reqs(s, kind), do: Store.list(s, kinds: [kind], half: "request")

  @spawn %{"op" => "spawn", "session" => "s9", "name" => "w", "spawn" => %{"task" => "x"}, "role" => "worker"}

  test "new: spawn is a request, the runner starts it with the whole command", %{store: s} do
    assert %{"accepted" => true, "session" => "s9"} = gate(@spawn, s)
    assert_receive {:started, d}
    assert d["cmd"]["name"] == "w" and d["cmd"]["spawn"] == %{"task" => "x"}
    refute_received {:old, _}
    assert [%{id: "s9", state: "done"}] = reqs(s, "spawn")
  end

  test "new: a spawn the topic cannot start yet is queued, not refused", %{store: s} do
    assert %{"accepted" => true, "queued" => true, "reason" => "topic_not_running"} =
             gate(%{@spawn | "session" => "s-detached"}, s)

    refute_received {:old, _}
  end

  test "a queued spawn wakes its parent at the request's end", %{store: s} do
    cmd = @spawn |> Map.put("session", "s-detached") |> Map.put("parent", "s-mgr")
    assert %{"queued" => true} = gate(cmd, s)

    assert %{data: %{"session" => "s-mgr", "request" => "spawn:s-detached"}} =
             Store.get(s, "wake", Polianka.Records.Requests.wake_id("spawn", "s-detached"), "request")
  end

  test "a spawn answered in time asks no wake", %{store: s} do
    assert %{"accepted" => true} = gate(Map.put(@spawn, "parent", "s-mgr"), s)
    assert Store.get(s, "wake", Polianka.Records.Requests.wake_id("spawn", "s9"), "request") == nil
  end

  test "new: every handoff command is its own request", %{store: s} do
    cmd = %{"op" => "handoff", "args" => %{"node" => "s9", "when" => "now"}}

    assert %{"accepted" => true, "session" => "s9", "handoff" => "now"} = gate(cmd, s)
    assert %{"accepted" => true, "handoff" => "after_task"} = gate(put_in(cmd["args"]["when"], "after_task"), s)
    assert_receive {:handoff, %{"when" => "now", "topic" => @t}}
    assert_receive {:handoff, %{"when" => "after_task"}}
    assert length(reqs(s, "handoff")) == 2
    refute_received {:old, _}
  end

  test "new: a resent handoff command (same command id) is one request", %{store: s} do
    cmd = %{"op" => "handoff", "cmd_id" => "c-1", "args" => %{"node" => "s9", "when" => "now"}}

    assert %{"accepted" => true, "handoff" => "now"} = gate(cmd, s)
    assert %{"accepted" => true, "handoff" => "now"} = gate(cmd, s)
    assert [%{id: "s9:handoff:c-1"}] = reqs(s, "handoff")
    assert_receive {:handoff, _}
    refute_receive {:handoff, _}, 200
    refute_received {:old, _}
  end

  test "the hub link threads its command id into gated commands only" do
    assert %{"cmd_id" => "k1"} = Link.with_cmd_id(%{"op" => "handoff"}, "k1")
    assert %{"cmd_id" => "own"} = Link.with_cmd_id(%{"op" => "spawn", "cmd_id" => "own"}, "k1")
    assert %{"cmd_id" => "k1"} = Link.with_cmd_id(%{"op" => "kill"}, "k1")
    assert %{"op" => "send"} == Link.with_cmd_id(%{"op" => "send"}, "k1")
  end

  test "other ops and the runner's own marked command run the command directly", %{store: s} do
    assert %{"old" => true} = gate(Map.put(@spawn, "records_request", "k"), s)
    assert %{"old" => true} = gate(%{"op" => "send", "session" => "s9"}, s)
    assert reqs(s, "spawn") == []
  end

  test "a store that refuses the write runs the command directly and logs it", %{store: s} do
    proxy = lossy_store(s, :refuse)
    log = capture_log(fn -> assert %{"old" => true} = gate(@spawn, proxy) end)
    assert log =~ "running the old command"
  end

  # no store process, or one that died mid-call: it may have committed before it went, so never run the command
  test "a store that is gone is an unknown outcome, never runs the command" do
    dead = spawn(fn -> :ok end)

    assert %{"accepted" => false, "unknown" => true} =
             Gate.handle(@spawn, &old/1, store: dead, topic: @t, wait_ms: 200)

    refute_received {:old, _}
  end

  test "a store that crashes after the write follows the request, never runs the command", %{store: s} do
    # registered: the store comes back under its name after the crash, as a supervised one does
    name = :gate_crash_store
    Process.register(lossy_store(s, :crash), name)
    assert %{"accepted" => true, "session" => "s9"} = gate(@spawn, name)
    assert_receive {:started, _}
    refute_received {:old, _}
    assert [%{id: "s9", state: "done"}] = reqs(s, "spawn")
  end

  # rule 7 under a lost reply: the write may have committed, so the gate never runs the command itself
  test "a write whose reply is lost follows the request, never runs the command", %{store: s} do
    proxy = lossy_store(s, :forward)
    assert %{"accepted" => true, "session" => "s9"} = gate(@spawn, proxy)
    assert_receive {:started, _}
    refute_received {:old, _}
    assert [%{id: "s9", state: "done"}] = reqs(s, "spawn")
  end

  test "a write with an unknown outcome and no request says so, never runs the command", %{store: s} do
    proxy = lossy_store(s, :drop)

    assert %{"accepted" => false, "unknown" => true, "error" => "spawn: " <> _} =
             Gate.handle(@spawn, &old/1, store: proxy, topic: @t, wait_ms: 200)

    refute_received {:old, _}
    assert reqs(s, "spawn") == []
  end

  # a store in front of `real` whose records writes go wrong for the caller: `:forward` writes and the reply times
  # out (a lost reply), `:drop` times out without writing, `:crash` writes and dies before replying, `:refuse`
  # answers a rules rejection without writing, `:pass` passes all; reads pass through
  defp lossy_store(real, mode) do
    spawn(fn -> proxy_loop(real, mode) end)
  end

  defp proxy_loop(real, mode) do
    receive do
      {:"$gen_call", from, {:dl, _, {:records, _, _}} = msg} when mode != :pass ->
        if mode in [:forward, :crash], do: GenServer.call(real, msg)
        if mode == :crash, do: restart_and_exit(real)
        GenServer.reply(from, if(mode == :refuse, do: {:error, {0, :not_sender}}, else: {:error, :timeout}))

      {:"$gen_call", from, msg} ->
        GenServer.reply(from, GenServer.call(real, msg))
    end

    proxy_loop(real, mode)
  end

  # die before replying; a plain proxy takes over the registered name first
  defp restart_and_exit(real) do
    {:registered_name, name} = Process.info(self(), :registered_name)
    Process.unregister(name)
    Process.register(lossy_store(real, :pass), name)
    exit(:crashed)
  end

  test "no topic store on this node (the hub) runs the old command" do
    assert %{"old" => true} = Gate.handle(@spawn, &old/1, topic: @t)
  end
end
