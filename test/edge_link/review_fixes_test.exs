defmodule Polianka.EdgeLinkReviewFixesTest do
  @moduledoc "Phase 1-2 review items B2, S5, S6, S9 for the edge link."
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.{EventStore, EdgeStore}
  alias Polianka.EdgeLink.{Core, Client}
  alias Polianka.Topic.HostAuth

  defmodule Flaky do
    @moduledoc "EventStore proxy: `mode(:starting)` fails meta_get like a store still opening; counts appends."
    use GenServer
    def start_link(real), do: GenServer.start_link(__MODULE__, real)
    def mode(p, m), do: GenServer.call(p, {:__mode, m})
    def appends(p), do: GenServer.call(p, :__appends)
    def init(real), do: {:ok, %{real: real, mode: :ok, appends: 0}}
    def handle_call({:__mode, m}, _, st), do: {:reply, :ok, %{st | mode: m}}
    def handle_call(:__appends, _, st), do: {:reply, st.appends, st}
    # Store calls arrive wrapped with the caller's deadline ({:dl, deadline, msg}).
    def handle_call({:dl, _, msg} = wrapped, _from, st) do
      case handle_inner(msg, st) do
        :pass -> forward(wrapped, msg, st)
        reply -> reply
      end
    end

    def handle_call(msg, _from, st) do
      case handle_inner(msg, st) do
        :pass -> forward(msg, msg, st)
        reply -> reply
      end
    end

    defp handle_inner({:meta_get, _}, %{mode: :starting} = st), do: {:reply, {:error, :starting}, st}
    defp handle_inner({:meta_get, _}, %{mode: :timeout} = st), do: {:reply, {:error, :timeout}, st}
    defp handle_inner({:raw, _, _, _}, %{mode: :put_fail} = st), do: {:reply, {:error, :timeout}, st}
    defp handle_inner(_, _), do: :pass

    defp forward(wrapped, msg, st) do
      st = if match?({:append, _, _}, msg), do: %{st | appends: st.appends + 1}, else: st
      {:reply, GenServer.call(st.real, wrapped, 15_000), st}
    end
  end

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "pe-lrf-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    on_exit(fn -> File.rm_rf(dir) end)
    Map.merge(ctx, %{store: store, dir: dir})
  end

  defp web(ctx) do
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "edge1"})
    HostAuth.reload()

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      HostAuth.reload()
    end)

    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: ctx.store)

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    Map.merge(ctx, %{core: core, port: port})
  end

  defp client(ctx, extra \\ []) do
    name = :"cl_#{System.unique_integer([:positive])}"

    opts =
      [
        name: name,
        url: "ws://127.0.0.1:#{ctx.port}/ws/edge",
        token: "tok1",
        edge: "edge1",
        db: Path.join(ctx.dir, "edge.db"),
        ping_ms: 200,
        dead_ms: 1_000,
        backoff_ms: 50,
        backoff_max_ms: 300
      ] ++ extra

    {:ok, pid} = Client.start_link(opts)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    name
  end

  defp until(f, ms \\ 10_000) do
    cond do
      f.() ->
        :ok

      ms <= 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        until(f, ms - 20)
    end
  end

  defp item(n, topic, sid \\ "s1"),
    do: %{"seq" => n, "sid" => sid, "topic" => topic, "ev" => %{"type" => "note", "payload" => %{"n" => n}}}

  defp ns(store, topic), do: for(e <- elem(EventStore.read(store, topic, 0, 1000), 1), do: e["payload"]["n"])

  # ---------------------------------------------------------------- grant restore (spec 13)

  test "welcome carries core's standing grants (fold of grant.changed), revoked stay revoked", ctx do
    gp = fn gid, cls ->
      %{"op" => "created", "grant" => gid, "class" => cls, "scope" => %{"topic" => "tg", "pattern" => "p"}}
    end

    {:ok, _} =
      EventStore.append(ctx.store, "tg", [
        %{"type" => "grant.changed", "payload" => gp.("g1", "jobs")},
        %{"type" => "grant.changed", "payload" => gp.("g2", "jobs")},
        %{"type" => "grant.changed", "payload" => %{"op" => "revoked", "grant" => "g2"}}
      ])

    {:ok, _} = Core.start_link(name: :core_grants, store: ctx.store)
    assert {:ok, %{grants: rows}} = Core.register("edge1", self(), :core_grants)
    by = Map.new(rows, &{&1["id"], &1})
    assert by["g1"]["state"] == "open" and by["g2"]["state"] == "revoked"

    path = Path.join(ctx.dir, "broker_grants.json")
    g = Polianka.Broker.Grants.restore(rows, path)
    assert g["g1"]["state"] == "open" and g["g1"]["topic"] == "tg" and g["g2"]["state"] == "revoked"
  end

  # ---------------------------------------------------------------- B2

  for mode <- [:starting, :timeout] do
    test "B2: store #{mode} -> no welcome, nothing cached, policy not defaulted; recovers", ctx do
      {:ok, flaky} = Flaky.start_link(ctx.store)
      :ok = EventStore.meta_put(ctx.store, "edge_policy", JSON.encode!(%{"grants" => %{"push" => true}}))
      :ok = EventStore.meta_put(ctx.store, "edge_seq:edge1", "2")
      Flaky.mode(flaky, unquote(mode))
      core = :"core_#{System.unique_integer([:positive])}"

      log =
        capture_log(fn ->
          {:ok, _} = Core.start_link(name: core, store: flaky)
          assert {:error, {:store, _}} = Core.register("edge1", self(), core)
          assert {:error, {:store, _}} = Core.events("edge1", [item(3, "ta")], core)
        end)

      assert log =~ "register refused"
      st = :sys.get_state(core)
      assert st.policy == nil
      assert st.seqs == %{}
      # fresh_check while the policy is unknown: refused, not answered from a guessed %{}
      assert %{"ok" => false} = Core.check("edge1", %{"class" => "push", "ref" => "r"}, core)

      Flaky.mode(flaky, :ok)
      assert {:ok, %{ack: 2, policy: %{"grants" => %{"push" => true}}}} = Core.register("edge1", self(), core)
      assert {:ok, 4, []} = Core.events("edge1", [item(3, "ta"), item(4, "ta")], core)
      assert ns(ctx.store, "ta") == [3, 4]
    end
  end

  test "B090: a store error while saving the policy is an error reply, the core keeps running", ctx do
    {:ok, flaky} = Flaky.start_link(ctx.store)
    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: flaky)
    Flaky.mode(flaky, :put_fail)

    capture_log(fn ->
      assert {:error, {:store, _}} = Core.put_policy(%{"grants" => %{"push" => true}}, core)
    end)

    assert Process.alive?(Process.whereis(core))
    Flaky.mode(flaky, :ok)
    assert :ok = Core.put_policy(%{"grants" => %{"push" => true}}, core)
  end

  test "B2: socket closes 1011 while the store is starting, edge reconnects and drains later", ctx do
    {:ok, flaky} = Flaky.start_link(ctx.store)
    Flaky.mode(flaky, :starting)
    ctx = web(%{ctx | store: flaky})

    capture_log(fn ->
      c = client(ctx)
      for n <- 1..3, do: Client.publish(c, "s1", "tb", %{"type" => "note", "payload" => %{"n" => n}})
      Process.sleep(600)
      refute Client.status(c).up
      assert Client.status(c).acked == 0
      Flaky.mode(flaky, :ok)
      until(fn -> Client.status(c).up and Client.status(c).acked == 3 end)
    end)

    assert ns(flaky, "tb") == [1, 2, 3]
  end

  # ---------------------------------------------------------------- S5

  test "S5: contiguous same-topic runs append in one store call", ctx do
    {:ok, flaky} = Flaky.start_link(ctx.store)
    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: flaky)
    assert {:ok, %{ack: 0}} = Core.register("edge1", self(), core)
    items = for(n <- 1..50, do: item(n, "ra")) ++ for(n <- 51..60, do: item(n, "rb")) ++ [item(61, "ra")]
    a0 = Flaky.appends(flaky)
    assert {:ok, 61, []} = Core.events("edge1", Enum.shuffle(items), core)
    assert Flaky.appends(flaky) - a0 == 3
    assert ns(ctx.store, "ra") == Enum.to_list(1..50) ++ [61]
    assert ns(ctx.store, "rb") == Enum.to_list(51..60)
    # a resend of the whole batch is a pure re-ack: no appends
    assert {:ok, 61, []} = Core.events("edge1", items, core)
    assert Flaky.appends(flaky) - a0 == 3
    # a gap stops the batch after the contiguous prefix
    assert {:ok, 63, []} = Core.events("edge1", [item(62, "ra"), item(63, "ra"), item(65, "ra")], core)
  end

  # ---------------------------------------------------------------- S6

  test "S6: a command left 'started' by a crash reports unknown and is not re-applied", ctx do
    ctx = web(ctx)
    db = EdgeStore.open(Path.join(ctx.dir, "edge.db"))
    EdgeStore.applied_put(db, "k1", %{"status" => "started", "at" => 1})
    EdgeStore.close(db)
    me = self()

    c =
      client(ctx,
        command_handler: fn cmd ->
          send(me, {:applied, cmd})
          "ok"
        end
      )

    until(fn -> Client.status(c).up end)
    {:ok, "pending"} = Core.command("edge1", "k1", %{"op" => "abort"}, 60_000, ctx.core)
    until(fn -> Core.command_status("k1", ctx.core)["status"] == "unknown" end)
    refute_received {:applied, _}

    # a fresh command is applied once and its record ends as applied
    {:ok, "pending"} = Core.command("edge1", "k2", %{"op" => "nudge"}, 60_000, ctx.core)
    assert_receive {:applied, %{"op" => "nudge"}}, 2_000
    until(fn -> Core.command_status("k2", ctx.core)["status"] == "applied" end)
    GenServer.stop(c)
    db = EdgeStore.open(Path.join(ctx.dir, "edge.db"))
    assert %{"status" => "applied"} = EdgeStore.applied_get(db, "k2")
    EdgeStore.close(db)
  end

  test "S6: the started record is durable while the handler runs", ctx do
    ctx = web(ctx)
    me = self()
    path = Path.join(ctx.dir, "edge.db")

    c =
      client(ctx,
        command_handler: fn _ ->
          send(me, :in_handler)
          receive(do: (:go -> "ok"))
        end
      )

    until(fn -> Client.status(c).up end)
    {:ok, "pending"} = Core.command("edge1", "k9", %{"op" => "x"}, 60_000, ctx.core)
    assert_receive :in_handler, 2_000
    # crash mid-apply (the handler blocks), then reopen edge.db
    pid = Process.whereis(c)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    d = EdgeStore.open(path)
    assert %{"status" => "started"} = EdgeStore.applied_get(d, "k9")
    EdgeStore.close(d)
  end

  # ---------------------------------------------------------------- S9

  test "S9: welcome.ack below the edge ack: loud log, banner, retained rows re-sent", ctx do
    ctx = web(ctx)
    c = client(ctx)
    for n <- 1..3, do: Client.publish(c, "s1", "tc", %{"type" => "note", "payload" => %{"n" => n}})
    until(fn -> Client.status(c).acked == 3 end)
    GenServer.stop(c)

    # core.db "restored": its edge seq is back at 1 and events 2..3 are gone
    {:ok, _} = EventStore.read(ctx.store, "tc", 0, 10)
    :ok = EventStore.meta_put(ctx.store, "edge_seq:edge1", "1")
    GenServer.stop(ctx.core)
    {:ok, _} = Core.start_link(name: ctx.core, store: ctx.store)

    log =
      capture_log(fn ->
        c = client(ctx)

        until(fn ->
          st = Client.status(c)
          st.up and st.acked == 3 and st.outbox == 0
        end)

        assert Client.status(c).banner =~ "Core lost acked events (core ack 1 < edge ack 3; 0 not recoverable)"
        GenServer.stop(c)
      end)

    assert log =~ "CORE ACK WENT BACKWARDS"
    assert {:ok, "3"} = EventStore.meta_get(ctx.store, "edge_seq:edge1")
    # ids dedupe: re-sent rows did not duplicate what core still had
    assert ns(ctx.store, "tc") == [1, 2, 3]
  end

  test "S9: EdgeStore keeps acked rows until prune; unack counts what is gone", ctx do
    db = EdgeStore.open(Path.join(ctx.dir, "e2.db"))
    for n <- 1..5, do: EdgeStore.put(db, "s", "t", "id#{n}", %{"n" => n})
    :ok = EdgeStore.ack(db, 2, 1_000)
    :ok = EdgeStore.ack(db, 4, 2_000)
    assert EdgeStore.count(db) == 1
    assert EdgeStore.prune(db, 1_500) == 2
    assert {3, 2} = EdgeStore.unack(db, 0, 4)
    assert EdgeStore.count(db) == 3
    assert EdgeStore.kv_get(db, "acked") == 0
    EdgeStore.close(db)
  end
end
