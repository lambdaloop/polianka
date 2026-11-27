defmodule Polianka.Commands.ShadowTest do
  use ExUnit.Case, async: false

  alias Polianka.Commands.{Dispatch, Parity, Shadow}
  alias Polianka.Topic

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_cmdshadow_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :cmd_shadow_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    :ok
  end

  setup do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn edge, id, frame ->
      send(me, {:native, self(), edge, id, frame})

      receive do
        {:reply, r} -> r
      after
        2000 -> {:error, "no reply"}
      end
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)
    :ok
  end

  defp create(name) do
    me = self()

    {:ok, r} =
      Topic.create(name,
        host: "edge-a",
        command: fn e, idem_key, cmd ->
          send(me, {:spawn, e, idem_key, cmd})
          {:ok, "pending"}
        end
      )

    r
  end

  test "a handled command and its result are events and the projection row ends done" do
    %{topic: t, manager: m} = create("shadow #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"})
    assert_receive {:native, task, "edge-a", _id, %{"cmd_id" => id}}
    assert id == c["id"]
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)
    Process.sleep(100)
    {:ok, rows} = Topic.rows(t, "commands")
    assert [%{"op" => "kill", "target" => ^m, "state" => "done"}] = Enum.filter(rows, &(&1["id"] == c["id"]))
  end

  test "a queueable command made while the topic had no edge goes out once the edge is there" do
    %{topic: t} = create("noedge #{System.unique_integer([:positive])}")
    pid = Topic.whereis(t)
    :sys.replace_state(pid, fn st -> %{st | native: nil} end)
    args = %{"rpc" => %{"type" => "prompt", "message" => "hi"}}

    assert {:ok, %{"id" => id, "status" => "queued"}} =
             Topic.command(t, %{"op" => "rpc", "node" => "m", "args" => args})

    refute_receive {:native, _, _, _, _}, 100

    :sys.replace_state(pid, fn st -> %{st | native: "edge-a"} end)
    send(pid, :resume_open)
    assert_receive {:native, task, "edge-a", ^id, %{"cmd_id" => ^id}}, 1_000
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    assert {:ok, %{"status" => "ok"}} = Topic.await_command(t, id, 2000)
  end

  test "a command the queue gives up on ends dead, a host refusal ends failed" do
    %{topic: t, manager: m} = create("dead #{System.unique_integer([:positive])}")
    cmd = fn -> Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"}) end

    {:ok, dead} = cmd.()
    assert_receive {:native, task, _, _, %{"cmd_id" => id}}
    assert id == dead["id"]
    send(task, {:reply, {:error, "bad_request"}})

    assert {:ok, %{"status" => "dead", "error" => "dead after 1 attempts: bad_request"}} =
             Topic.await_command(t, id, 2000)

    {:ok, refused} = cmd.()
    assert_receive {:native, task, _, _, %{"cmd_id" => id2}}
    assert id2 == refused["id"]
    send(task, {:reply, {:ok, %{"accepted" => false, "error" => "no"}}})
    assert {:ok, %{"status" => "failed"}} = Topic.await_command(t, id2, 2000)

    Process.sleep(100)
    {:ok, rows} = Topic.rows(t, "commands")
    assert %{"state" => "dead", "reason" => "dead after 1 attempts: bad_request"} = Enum.find(rows, &(&1["id"] == id))
    assert %{"state" => "failed"} = Enum.find(rows, &(&1["id"] == id2))
    {:ok, ms} = Topic.rows(t, "message_status")
    assert %{"state" => "failed"} = Enum.find(ms, &(&1["cmd_id"] == id))
  end

  test "retrying a dead command sends the same id again as a new attempt and the rows start over" do
    %{topic: t, manager: m} = create("retry #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"})
    id = c["id"]
    assert_receive {:native, task, _, key1, %{"cmd_id" => ^id}}
    assert key1 == id
    send(task, {:reply, {:error, "bad_request"}})
    assert {:ok, %{"status" => "dead"}} = Topic.await_command(t, id, 2000)

    assert {:ok, %{"id" => ^id, "status" => "sent", "attempt" => 2} = again} = Topic.retry_command(t, id)
    refute Map.has_key?(again, "error")
    # a new idem key for the edge and core, the same cmd_id in the frame
    assert_receive {:native, task, _, key2, %{"cmd_id" => ^id}}
    assert key2 == id <> "~2"
    # a second click while it is open changes nothing
    assert {:ok, %{"attempt" => 2, "status" => "sent"}} = Topic.retry_command(t, id)
    refute_receive {:native, _, _, _, _}, 100

    Process.sleep(100)
    {:ok, rows} = Topic.rows(t, "commands")
    assert %{"state" => "queued", "reason" => nil} = Enum.find(rows, &(&1["id"] == id))
    {:ok, ms} = Topic.rows(t, "message_status")
    assert %{"state" => "sending", "attempts" => 2, "reason" => nil} = Enum.find(ms, &(&1["cmd_id"] == id))

    send(task, {:reply, {:ok, %{"accepted" => true}}})
    assert {:ok, %{"status" => "ok", "attempt" => 2}} = Topic.await_command(t, id, 2000)
    Process.sleep(100)
    {:ok, rows} = Topic.rows(t, "commands")
    assert %{"state" => "done"} = Enum.find(rows, &(&1["id"] == id))
    assert {:error, :not_found} = Topic.retry_command(t, "c_nope")
  end

  test "a command that expired long ago is retried as a fresh one: a transient error goes out again, not expired" do
    %{topic: t, manager: m} = create("retryage #{System.unique_integer([:positive])}")
    {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"})
    id = c["id"]
    # a control command has 60 s: pretend it was made an hour ago
    long_ago = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()

    :sys.replace_state(Topic.whereis(t), fn st ->
      %{st | commands: Map.update!(st.commands, id, &Map.put(&1, "created_at", long_ago))}
    end)

    assert_receive {:native, task, _, _, %{"cmd_id" => ^id}}
    send(task, {:reply, {:error, "bad_request"}})
    assert {:ok, %{"status" => "dead"}} = Topic.await_command(t, id, 2000)

    assert {:ok, %{"attempt" => 2, "retried_at" => retried_at}} = Topic.retry_command(t, id)
    assert is_binary(retried_at)
    assert_receive {:native, task, _, key2, %{"cmd_id" => ^id}}
    assert key2 == id <> "~2"
    send(task, {:reply, {:error, :busy}})
    # still a live command: the queue backs off and sends it again
    assert_receive {:native, task, _, ^key2, %{"cmd_id" => ^id}}, 2_000
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    assert {:ok, %{"status" => "ok", "attempt" => 2}} = Topic.await_command(t, id, 2000)
  end

  test "a retried command keeps its retried_at when the topic restores its log" do
    old = %{"id" => "c1", "status" => "dead", "created_at" => "2020-01-01T00:00:00Z"}
    ev = fn c -> %{"type" => "command.created", "payload" => %{"cmd" => c}} end
    again = %{"id" => "c1", "status" => "sent", "attempt" => 2, "retried_at" => "2026-01-01T00:00:00Z"}
    assert %{"c1" => %{"retried_at" => "2026-01-01T00:00:00Z"}} = Shadow.fold(%{"c1" => old}, ev.(again))
  end

  test "a queued command past its expires_at ends expired, also while no edge is connected" do
    %{topic: t} = create("expq #{System.unique_integer([:positive])}")
    pid = Topic.whereis(t)
    :sys.replace_state(pid, fn st -> %{st | native: nil} end)
    args = %{"rpc" => %{"type" => "prompt", "message" => "hi"}}

    assert {:ok, %{"id" => id, "status" => "queued", "expires_at" => exp}} =
             Topic.command(t, %{"op" => "rpc", "node" => "m", "args" => args})

    assert is_binary(exp)
    # one that has not passed yet stays queued across a tick
    send(pid, :parity_tick)
    assert {:ok, %{"status" => "queued"}} = Topic.get_command(t, id)

    past = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.to_iso8601()

    :sys.replace_state(pid, fn st ->
      %{st | commands: Map.update!(st.commands, id, &Map.put(&1, "expires_at", past))}
    end)

    send(pid, :parity_tick)
    assert {:ok, %{"status" => "expired", "error" => err}} = Topic.await_command(t, id, 2000)
    assert err =~ "expired"
    Process.sleep(100)
    {:ok, rows} = Topic.rows(t, "commands")
    assert %{"state" => "expired"} = Enum.find(rows, &(&1["id"] == id))
    {:ok, ms} = Topic.rows(t, "message_status")
    assert %{"state" => "expired"} = Enum.find(ms, &(&1["cmd_id"] == id))

    # an edge that comes later does not send an expired command
    :sys.replace_state(pid, fn st -> %{st | native: "edge-a"} end)
    send(pid, :resume_open)
    refute_receive {:native, _, _, _, _}, 200
  end

  test "a retry folds the same way on restore: the latest attempt wins" do
    old = %{"id" => "c1", "status" => "dead", "error" => "x"}
    ev = fn c -> %{"type" => "command.created", "payload" => %{"cmd" => c}} end
    cmds = Shadow.fold(%{"c1" => old}, ev.(%{"id" => "c1", "status" => "sent", "attempt" => 2}))
    assert %{"c1" => %{"status" => "sent", "attempt" => 2}} = cmds
    # a replayed first attempt does not undo it
    assert %{"c1" => %{"attempt" => 2}} = Shadow.fold(cmds, ev.(%{"id" => "c1", "status" => "sent"}))
  end

  test "dead and expired commands are final for parity and shadow results" do
    assert %{"state" => "dead"} = Shadow.result(%{"id" => "c", "status" => "dead", "error" => "x"})
    assert %{"state" => "expired"} = Shadow.result(%{"id" => "c", "status" => "expired"})
    assert %{"final" => "dead", "ok" => false} = Dispatch.to_result(nil, {:error, :dead, "x", 2})
    assert %{"final" => "expired"} = Dispatch.to_result(nil, {:error, :expired, "x", 2})
    refute Map.has_key?(Dispatch.to_result(nil, {:error, "boom"}), "final")
    assert Parity.legacy_state(%{"status" => "dead"}) == :failed
  end

  test "the parity tick logs a projection that disagrees with a final hub command" do
    dir = Path.join(System.tmp_dir!(), "pe_parity_#{System.unique_integer([:positive])}")
    Application.put_env(:polianka, :parity_dir, dir)
    on_exit(fn -> Application.delete_env(:polianka, :parity_dir) end)
    r = Parity.report(Polianka.Projection.new(), %{"c9" => %{"status" => "ok"}})
    Parity.log("t1", r)
    assert File.read!(Path.join(dir, "commands.jsonl")) =~ ~s("id":"c9")
  end

  test "a parity tick that cannot write its log does not take the topic server down" do
    dir = Path.join(System.tmp_dir!(), "pe_parity_ro_#{System.unique_integer([:positive])}")
    File.write!(dir, "a file where the log directory should be")
    Application.put_env(:polianka, :parity_dir, dir)
    on_exit(fn -> Application.delete_env(:polianka, :parity_dir) end)
    %{topic: t} = create("tick #{System.unique_integer([:positive])}")
    pid = Topic.whereis(t)
    :sys.replace_state(pid, fn st -> %{st | commands: Map.put(st.commands, "c9", %{"status" => "ok"})} end)
    ref = Process.monitor(pid)
    send(pid, :parity_tick)
    # a message served after the tick: a crashed server would not answer
    assert %{topic: ^t} = :sys.get_state(pid)
    refute_receive {:DOWN, ^ref, _, _, _}, 200
    assert Topic.whereis(t) == pid
  end

  test "parity lists a hub command the projection does not know and a state mismatch" do
    proj = Polianka.Projection.new()
    r = Parity.report(proj, %{"c1" => %{"status" => "ok"}})
    assert r.checked == 1
    assert [%{"id" => "c1", "why" => "missing in projection"}] = r.diffs
  end

  defp ev(type, p, sec),
    do: %{
      "id" => "p#{sec}#{type}",
      "topic" => "t1",
      "seq" => sec,
      "type" => type,
      "class" => "control",
      "origin" => "core",
      "ts" => "2026-11-25T00:00:0#{sec}Z",
      "payload" => p
    }

  defp fold(evs), do: Enum.reduce(evs, Polianka.Projection.new(), &Polianka.Projection.apply(&2, &1))
  @now_ms 1_764_000_000_000

  test "bubble parity: the row and the old derivation from the hub command agree on every scenario" do
    c = fn id, extra -> {id, Map.merge(%{"status" => "ok", "created_at" => "2025-11-24T15:19:00Z"}, extra)} end
    created = fn id -> ev("command.created", %{"cmd_id" => id, "target" => "s1"}, 1) end
    deliv = fn id, how -> ev("input.delivered", %{"node" => "s1", "cmd" => id, "how" => how}, 2) end

    proj =
      fold([
        created.("a"),
        deliv.("a", "prompt"),
        created.("b"),
        deliv.("b", "restarting"),
        created.("c"),
        ev("command.result", %{"cmd_id" => "c", "state" => "failed"}, 2),
        created.("d"),
        ev("command.expired", %{"cmd_id" => "d"}, 2),
        created.("e"),
        deliv.("e", "queued"),
        deliv.("e", "injected")
      ])

    cmds =
      Map.new([
        c.("a", %{"delivered" => %{"how" => "prompt"}}),
        c.("b", %{
          "delivered" => %{"how" => "restarting"},
          "created_at" => DateTime.to_iso8601(DateTime.from_unix!(@now_ms, :millisecond))
        }),
        c.("c", %{"status" => "failed"}),
        c.("d", %{"status" => "expired"}),
        c.("e", %{"delivered" => %{"how" => "injected"}})
      ])

    assert %{checked: 5, diffs: []} = Parity.report(:bubble, proj, cmds, @now_ms)
  end

  test "bubble parity lists a row that lags the hub command and a missing row" do
    proj = fold([ev("command.created", %{"cmd_id" => "a", "target" => "s1"}, 1)])
    cmds = %{"a" => %{"status" => "ok", "delivered" => %{"how" => "prompt"}}, "z" => %{"status" => "failed"}}
    r = Parity.report(:bubble, proj, cmds, @now_ms)

    assert [%{"id" => "a", "hub" => :delivered, "projection" => :sending}, %{"id" => "z", "projection" => :sending}] =
             Enum.sort_by(r.diffs, & &1["id"])
  end
end
