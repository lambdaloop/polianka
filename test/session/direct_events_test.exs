Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.DirectEventsTest do
  @moduledoc """
  Step 21: a session with flag `:direct_events` appends to core.db through `Topic.Writer` (no EdgeLink),
  holds its jcode socket while the store is down or slow and loses no event across a store restart.
  """
  use ExUnit.Case, async: false
  @moduletag capture_log: true
  alias Polianka.Events.Shadow
  alias Polianka.{EventStore, Flags}
  alias Polianka.EventStore.Reader
  alias Polianka.Jcode.Daemon
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Test.FakeHarness
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    n = System.unique_integer([:positive])
    id = "de-#{n}"
    topic = "t_de#{n}"
    base = Path.join(System.tmp_dir!(), "pe-de-#{n}-#{System.os_time(:nanosecond)}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"direct_store_#{n}"
    db = Path.join(base, "core.db")
    old = Application.get_env(:polianka, Polianka.Topic)
    old_sink = Application.get_env(:polianka, :test_event_sink)
    Application.put_env(:polianka, :test_event_sink, nil)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(old, :store_name, name))
    start_store(name, db)
    :ok = Flags.set(:direct_events, topic, true, name)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, v2: true, seq: true, ring: 1000)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      Application.put_env(:polianka, Polianka.Topic, old)
      Application.put_env(:polianka, :test_event_sink, old_sink)
      File.rm_rf(base)
    end)

    opts = [id: id, topic: topic, home: home, run: run, cwd: base, policy: %{}]
    {:ok, id: id, topic: topic, h: h, store: name, db: db, opts: opts}
  end

  defp poll(f, deadline) do
    cond do
      v = f.() -> v
      System.monotonic_time(:millisecond) > deadline -> nil
      true -> Process.sleep(25) && poll(f, deadline)
    end
  end

  defp start_store(name, db) do
    args = [path: db, name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    {:ok, _} = start_supervised(Elixir.Supervisor.child_spec({EventStore, args}, id: name))
  end

  defp wait(f, ms \\ 20_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    poll(f, deadline) || flunk("timed out")
  end

  defp boot(%{id: id, opts: opts}) do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> (try do Server.info(id).status rescue _ -> nil catch _, _ -> nil end) == :idle end)
  end

  defp rows(store, topic) do
    case Reader.read(store, topic, 0, 1000) do
      {:ok, r} -> r
      _ -> []
    end
  end

  defp types(c, kinds \\ ~w(text_done turn_done tool_done)), do: for(%{"type" => t} <- rows(c.store, c.topic), t in kinds, do: t)
  defp tool_ids(c), do: for(%{"type" => "tool_done", "payload" => %{"call_id" => i}} <- rows(c.store, c.topic), do: i)
  defp tool(h, i), do: FakeHarness.push(h, %{ev: "tool_done", session_id: "fake-1", call_id: "c#{i}", name: "bash", output: "o#{i}"})
  defp mailbox(id), do: Process.info(GenServer.whereis(Server.via(id)), :message_queue_len) |> elem(1)

  test "events reach core.db through the topic writer, deltas only the page", %{id: id, topic: topic, h: h, store: store} = c do
    boot(c)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "node:" <> id)
    :ok = Server.send_message(id, "hi", cmd_id: "d1")
    wait(fn -> types(c) == ~w(text_done turn_done) end)
    assert_receive {:stream, ^id, %{"ev" => "text_delta", "text" => "hello"}}, 2_000
    assert Enum.all?(rows(store, topic), &(&1["type"] != "text_delta"))
    assert Enum.all?(for(%{"node" => n} = r <- rows(store, topic), r["type"] == "turn_done", do: n), &is_binary/1)
    assert %{"edge" => _} = EventStore.entity_get(store, "session_owner", id)
    assert Polianka.Topic.Writer.whereis(topic)
    assert h
  end

  test "store down mid-turn: reading pauses, every event lands once and in order after it is back", %{id: id, store: store, db: db, h: h} = c do
    boot(c)
    tool(h, 1)
    wait(fn -> tool_ids(c) == ["c1"] end)
    stop_supervised(store)
    for i <- 2..12, do: tool(h, i)
    :ok = Server.send_message(id, "during", cmd_id: "d2")
    wait(fn -> Map.get(:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1), :sink_backlog) end)
    assert mailbox(id) < 500
    start_store(store, db)
    wait(fn -> length(tool_ids(c)) == 12 and "turn_done" in types(c) end, 40_000)
    assert tool_ids(c) == for(i <- 1..12, do: "c#{i}")
    assert types(c, ~w(text_done turn_done)) == ~w(text_done turn_done)
    wait(fn -> not Map.has_key?(:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1), :sink_backlog) end)
  end

  test "a restart of the session while the store is down resumes after the committed seq", %{id: id, store: store, db: db, h: h} = c do
    boot(c)
    tool(h, 1)
    wait(fn -> tool_ids(c) == ["c1"] end)
    stop_supervised(store)
    for i <- 2..6, do: tool(h, i)
    wait(fn -> Map.get(:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1), :sink_backlog) end)
    pid = GenServer.whereis(Server.via(id))
    Process.exit(pid, :kill)
    start_store(store, db)
    wait(fn -> (p = GenServer.whereis(Server.via(id))) && p != pid && length(tool_ids(c)) == 6 end, 40_000)
    assert tool_ids(c) == for(i <- 1..6, do: "c#{i}")
  end

  test "a store that does not answer: the session waits 2 s per try and its mailbox stays small", %{id: id, store: store, h: h} = c do
    boot(c)
    tool(h, 1)
    wait(fn -> tool_ids(c) == ["c1"] end)
    pid = Process.whereis(store)
    :sys.suspend(pid)
    for i <- 2..300, do: tool(h, i)

    peak =
      Enum.reduce(1..30, 0, fn _, m ->
        Process.sleep(100)
        max(m, mailbox(id))
      end)

    assert peak < 500
    :sys.resume(pid)
    wait(fn -> length(tool_ids(c)) == 300 end, 60_000)
    assert tool_ids(c) == for(i <- 1..300, do: "c#{i}")
  end

  test "ring overflow while the store is down: resync_required, a full attach, events keep flowing", %{id: id, store: store, db: db, h: h, opts: opts, topic: topic} do
    FakeHarness.stop(h)
    run = opts[:run]
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, v2: true, seq: true, ring: 10)
    c = %{id: id, opts: opts, store: store, topic: topic}
    boot(c)
    tool(h, 1)
    wait(fn -> tool_ids(c) == ["c1"] end)
    stop_supervised(store)
    for i <- 2..40, do: tool(h, i)
    wait(fn -> Map.get(:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1), :sink_backlog) end)
    pid = GenServer.whereis(Server.via(id))
    Process.exit(pid, :kill)
    start_store(store, db)
    wait(fn -> (p = GenServer.whereis(Server.via(id))) && p != pid && (try do Server.info(id).status rescue _ -> nil catch _, _ -> nil end) == :idle end, 40_000)
    assert Map.get(:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1), :jcode_seq) == nil
    tool(h, 41)
    wait(fn -> "c41" in tool_ids(c) end)
    assert tool_ids(c) |> Enum.uniq() == tool_ids(c)
    FakeHarness.stop(h)
  end

  # the edge link stays authoritative: a stand-in link stamps like EdgeLink.Core and appends
  defp link(store, edge) do
    receive do
      {:"$gen_call", from, {:pub, sid, topic, ev}} ->
        ev = Shadow.expected(ev, sid, edge)
        {:ok, _} = EventStore.append(store, topic, [ev], 5_000)
        GenServer.reply(from, {:ok, ev["id"]})
      _ -> :ok
    end

    link(store, edge)
  end

  test "shadow mode: the link writes, the rows match what the direct path would write", %{id: id, store: store, topic: topic, h: h, opts: opts} = c do
    :ok = Flags.set(:direct_events, topic, false, store)
    :ok = Flags.set(:direct_events_shadow, topic, true, store)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"shadow_link_#{id}"
    Process.register(spawn_link(fn -> link(store, Daemon.edge_id()) end), name)
    if is_nil(Process.whereis(Shadow)), do: start_supervised!({Shadow, out: Path.join(System.tmp_dir!(), "shadow-#{id}.jsonl"), tick: false})
    {:ok, _} = Supervisor.start(Keyword.put(opts, :link, name))
    wait(fn -> (try do Server.info(id).status rescue _ -> nil catch _, _ -> nil end) == :idle end)
    for i <- 1..5, do: tool(h, i)
    wait(fn -> length(tool_ids(c)) == 5 end)
    assert tool_ids(c) == for(i <- 1..5, do: "c#{i}")
    :ok = Shadow.settle()
    out = :sys.get_state(Shadow).out
    mine = out |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1) |> Enum.filter(&(&1["topic"] == topic))
    assert [%{"expected" => n, "mismatches" => 0, "order_ok" => true}] = mine
    assert n >= 5
  end
end
