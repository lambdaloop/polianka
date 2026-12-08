defmodule Polianka.Records.MessageRow2Test do
  @moduledoc """
  issues.md row 2: a web send to a node topic showed a red "Not sent (still running)" toast: the hub waited on the
  node and nothing was stored first. Now the send is stored as a request and answered queued at once, whatever
  the node does (NeverRefused, DraftOnlyOnAccept); a node whose caps are unknown gets the old path, unchanged.
  """
  use ExUnit.Case, async: false
  alias Polianka.Test.D1Monitors

  @moduletag :capture_log
  @moduletag :tmp_dir

  alias Polianka.Commands.Native
  alias Polianka.EventStore
  alias Polianka.Records.{Message, Store, Switch}
  alias Polianka.TopicLink.{Catalog, Hub}

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"row2_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "c.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: store
    )

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"row2_hub_#{System.unique_integer([:positive])}"
    start_supervised!({Hub, name: hub, store: store}, id: hub)
    Polianka.Config.put_test(:test_topic_link_owner, enabled: true, store: store, hub: hub)
    :ok = Catalog.put(store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    :persistent_term.erase({Hub, :caps, "t1"})
    on_exit(fn -> :persistent_term.erase({Hub, :caps, "t1"}) end)
    {:ok, store: store, hub: hub}
  end

  defp send_frame, do: %{"op" => "send", "topic" => "t1", "args" => %{"message" => "hello", "session" => "a"}}

  defp cap(_s), do: Hub.remember_caps("t1", Switch.caps())

  defp hello,
    do: %{
      "proto" => 1,
      "mode" => "normal",
      "topic" => "t1",
      "home" => "m1",
      "node_epoch" => 1,
      "window_epoch" => 1,
      "schema_version" => 1,
      "head_seq" => 0,
      "acked_seq" => 0,
      "release" => "r",
      "caps" => ["append" | Switch.caps()]
    }

  test "node offline, message cap known: stored and answered queued at once, a retry adds nothing", %{store: s} do
    cap(s)
    {us, res} = :timer.tc(fn -> Native.command("e1", "c9", send_frame(), 30_000) end)
    assert {:ok, %{"queued" => true, "id" => "topic:c9", "status" => "queued"}} = res
    assert us < 1_000_000
    r = Store.get(s, "message", "topic:c9", "request")
    assert %{state: "new", owner: "node:t1", writer: "lili"} = r
    assert Message.command_of(r)["args"]["message"] == "hello"
    assert {:ok, _} = Native.command("e1", "c9", send_frame(), 30_000)
    assert length(Store.list(s, kinds: ["message"])) == 1
    assert D1Monitors.violations(s) == []
  end

  test "node offline, caps unknown: the old answer, nothing stored", %{store: s} do
    assert {:error, text} = Native.command("e1", "c9", send_frame(), 2_000)
    assert text =~ "offline"
    assert Store.list(s, kinds: ["message"]) == []
  end

  test "node up but silent: queued at once, the hub inbox is not used", %{store: s, hub: hub} do
    cap(s)
    assert {:ok, _} = Hub.register(hub, "t1", self(), hello())
    {us, res} = :timer.tc(fn -> Native.command("e1", "c10", send_frame(), 30_000) end)
    assert {:ok, %{"queued" => true}} = res
    assert us < 1_000_000
    refute_receive {:topic_push, %{"t" => "cmds"}}, 300
  end

  test "model settings are not messages: they still go through the inbox (lane B)", %{store: s, hub: hub} do
    cap(s)
    assert {:ok, _} = Hub.register(hub, "t1", self(), hello())
    frame = %{"op" => "rpc", "topic" => "t1", "rpc" => %{"type" => "set_model", "model" => "m"}}
    Task.start(fn -> Native.command("e1", "c11", frame, 2_000) end)
    assert_receive {:topic_push, %{"t" => "cmds", "cmds" => [%{"id" => "topic:c11"}]}}, 2_000
    assert Store.list(s, kinds: ["message"]) == []
  end
end

defmodule Polianka.Records.MessageRow9Test do
  @moduledoc """
  issues.md row 9: TUI prompts came 72-86 s late, doubled or out of order: the TUI path went through the hub. Now
  the node's cli socket stores the message in the topic store at once (id = the client's id, so a resend adds
  nothing) and the node's reconciler hands each to the session once, in send order (TuiWorks, OnceEach).
  """
  use ExUnit.Case, async: false
  alias Polianka.Test.D1Monitors

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Edge.Runtime
  alias Polianka.Records.{Message, Store, Switch}
  alias Polianka.TopicNode.{Boot, CliSocket}

  setup do
    base = Path.join(System.tmp_dir!(), "pe-r9-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "t1"))
    File.chmod!(Path.join(base, "t1"), 0o700)
    on_exit(fn -> File.rm_rf(base) end)
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    rt = :"r9_rt_#{System.unique_integer([:positive])}"
    ropts = [name: rt, root: Path.join(base, "t1"), edge: "e1", boot: false, hosts: false, watch_rows: false]
    start_supervised!({Runtime, [root_watch_ms: 0] ++ ropts}, id: rt)
    cfg = Boot.config(id: "t1", topics_dir: base, halt: false, release_sha: "abc", close_wait_ms: 500)
    s = start_store(:event_store)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"r9_sock_#{System.unique_integer([:positive])}"
    start_supervised!({CliSocket, [name: name, cfg: cfg, runtime: rt, records_store: s]}, id: name)
    {:ok, sock: Path.join([base, "t1", "cli.sock"]), store: s}
  end

  defp call(sock, req) do
    {:ok, c} = :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :line], 2_000)
    :ok = :gen_tcp.send(c, JSON.encode!(req) <> "\n")
    {:ok, line} = :gen_tcp.recv(c, 0, 5_000)
    :gen_tcp.close(c)
    JSON.decode!(line)
  end

  defp op(id, text),
    do: %{
      "verb" => "op",
      "cmd" => %{"op" => "rpc", "client_id" => id, "rpc" => %{"type" => "prompt", "message" => text}}
    }

  test "stored at once, resend adds nothing, handed once each in order", %{sock: sock, store: s} do
    assert %{"ok" => true, "queued" => true, "id" => "k1"} = call(sock, op("k1", "first"))
    assert %{"ok" => true, "queued" => true, "id" => "k2"} = call(sock, op("k2", "second"))
    assert %{"ok" => true, "id" => "k1"} = call(sock, op("k1", "first"))
    assert length(Store.list(s, kinds: ["message"])) == 2

    {:ok, got} = Agent.start(fn -> [] end)
    hand = fn r -> Agent.update(got, &(&1 ++ [r.id])) && {:ok, %{"accepted" => true}} end
    delivered? = fn r -> Agent.get(got, &(r.id in &1)) end
    st = %{store: s, hand: hand, delivered?: delivered?}
    start_runner(s, reconciler: Message, kinds: ["message"], owner: "node:t1", state: st)

    await_request_state(s, "message", "k1", "done")
    await_request_state(s, "message", "k2", "done")
    Process.sleep(150)
    assert Agent.get(got, & &1) == ["k1", "k2"]
    assert D1Monitors.violations(s) == []
  end

  # recs.qnt:703 TuiNoHole (tuiShown <= log length) and :733 TuiCurrent (after: tuiShown == log length, hub or not):
  # the TUI shows the jcode session itself, so its view is the session log; the node's part is that every TUI
  # message reaches that log with no hub on the path. The monitors: TuiNoHole is watched from the cli socket,
  # TuiCurrent reads late TUI messages (a stuck one turns it nonzero past the bound).
  test "TuiNoHole and TuiCurrent: TUI messages reach the session log with no hub, monitors zero", c do
    alias Polianka.Records.Monitors
    Monitors.unwatch_all()
    on_exit(&Monitors.unwatch_all/0)
    row = fn r, p -> Enum.find(r.rows, &(&1.prop == p)) end

    for {id, text} <- [{"t1", "a"}, {"t2", "b"}, {"t3", "c"}], do: %{"ok" => true} = call(c.sock, op(id, text))
    assert row.(Monitors.run(stores: [c.store]), "TuiNoHole").status == :zero

    # not delivered yet, a day on: the liveness monitor sees the stuck TUI messages
    late = Monitors.run(stores: [c.store], now: System.system_time(:millisecond) + 86_400_000)
    assert %{status: :nonzero, count: 3} = row.(late, "TuiCurrent")

    {:ok, log} = Agent.start(fn -> [] end)
    hand = fn r -> Agent.update(log, &(&1 ++ [r.id])) && {:ok, %{"accepted" => true}} end
    st = %{store: c.store, hand: hand, delivered?: fn r -> Agent.get(log, &(r.id in &1)) end}
    start_runner(c.store, reconciler: Message, kinds: ["message"], owner: "node:t1", state: st)
    for id <- ~w(t1 t2 t3), do: await_request_state(c.store, "message", id, "done")

    # the session log holds each TUI message once, in order, without holes; the view is current
    assert Agent.get(log, & &1) == ~w(t1 t2 t3)
    after_day = Monitors.run(stores: [c.store], now: System.system_time(:millisecond) + 86_400_000)
    assert %{status: :zero, count: 0} = row.(after_day, "TuiCurrent")
    assert %{status: :zero} = row.(after_day, "TuiNoHole")
  end

  test "a non-message op runs on the runtime as before, nothing stored", %{sock: sock, store: s} do
    reply = call(sock, %{"verb" => "op", "cmd" => %{"op" => "presence_ping"}})
    assert reply["ok"] == true
    assert Store.list(s, kinds: ["message"]) == []
  end
end
