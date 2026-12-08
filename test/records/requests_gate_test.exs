defmodule Polianka.Records.Requests.GateTest do
  @moduledoc """
  Shared-edits entry E: with the topic's switch "new", a `spawn` or `handoff` command from outside the runner is
  written as a request and the topic's runner applies it; "old", the runner's own marked command and a records
  fault run the old command unchanged.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import ExUnit.CaptureLog
  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.Requests.{Gate, Handoff, Spawn}
  alias Polianka.Records.Store
  alias Polianka.Records.Switch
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
    {:ok, _} = Switch.set(s, "lili", "spawn", @t, "new")

    assert %{"accepted" => true, "session" => "s9"} = gate(@spawn, s)
    assert_receive {:started, d}
    assert d["cmd"]["name"] == "w" and d["cmd"]["spawn"] == %{"task" => "x"}
    refute_received {:old, _}
    assert [%{id: "s9", state: "done"}] = reqs(s, "spawn")
  end

  test "new: a spawn the topic cannot start yet is queued, not refused", %{store: s} do
    {:ok, _} = Switch.set(s, "lili", "spawn", @t, "new")

    assert %{"accepted" => true, "queued" => true, "reason" => "topic_not_running"} =
             gate(%{@spawn | "session" => "s-detached"}, s)

    refute_received {:old, _}
  end

  test "new: every handoff command is its own request", %{store: s} do
    {:ok, _} = Switch.set(s, "lili", "handoff", @t, "new")
    cmd = %{"op" => "handoff", "args" => %{"node" => "s9", "when" => "now"}}

    assert %{"accepted" => true, "session" => "s9", "handoff" => "now"} = gate(cmd, s)
    assert %{"accepted" => true, "handoff" => "after_task"} = gate(put_in(cmd["args"]["when"], "after_task"), s)
    assert_receive {:handoff, %{"when" => "now", "topic" => @t}}
    assert_receive {:handoff, %{"when" => "after_task"}}
    assert length(reqs(s, "handoff")) == 2
    refute_received {:old, _}
  end

  test "new: a resent handoff command (same command id) is one request", %{store: s} do
    {:ok, _} = Switch.set(s, "lili", "handoff", @t, "new")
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

  test "old, other ops and the runner's own marked command run the old command", %{store: s} do
    assert %{"old" => true} = gate(@spawn, s)
    {:ok, _} = Switch.set(s, "lili", "spawn", @t, "new")
    assert %{"old" => true} = gate(Map.put(@spawn, "records_request", "k"), s)
    assert %{"old" => true} = gate(%{"op" => "send", "session" => "s9"}, s)
    assert reqs(s, "spawn") == []
  end

  test "a store that cannot be read runs the old command and logs it" do
    dead = spawn(fn -> :ok end)
    log = capture_log(fn -> assert %{"old" => true} = gate(@spawn, dead) end)
    assert log =~ "running the old command"
  end

  test "no topic store on this node (the hub) runs the old command" do
    assert %{"old" => true} = Gate.handle(@spawn, &old/1, topic: @t)
  end
end
