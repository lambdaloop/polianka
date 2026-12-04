Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.DirectEventsTest do
  @moduledoc """
  Step 21: a session appends to core.db through `Topic.Writer` (no EdgeLink),
  holds its jcode socket while the store is down or slow and loses no event across a store restart.
  """
  use ExUnit.Case, async: false
  @moduletag capture_log: true
  alias Polianka.EventStore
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

    wait(fn ->
      try do
        Server.info(id).status
      rescue
        _ -> nil
      catch
        _, _ -> nil
      end == :idle
    end)
  end

  defp rows(store, topic) do
    case Reader.read(store, topic, 0, 1000) do
      {:ok, r} -> r
      _ -> []
    end
  end

  defp types(c, kinds \\ ~w(text_done turn_done tool_done)),
    do: for(%{"type" => t} <- rows(c.store, c.topic), t in kinds, do: t)

  defp tool_ids(c), do: for(%{"type" => "tool_done", "payload" => %{"call_id" => i}} <- rows(c.store, c.topic), do: i)

  defp tool(h, i),
    do: FakeHarness.push(h, %{ev: "tool_done", session_id: "fake-1", call_id: "c#{i}", name: "bash", output: "o#{i}"})

  defp mailbox(id), do: Process.info(GenServer.whereis(Server.via(id)), :message_queue_len) |> elem(1)

  test "events reach core.db through the topic writer, deltas only the page",
       %{id: id, topic: topic, h: h, store: store} = c do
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

  test "on a topic node each text chunk goes to the link once (twice doubled the hub page's text)", %{id: id} = c do
    boot(c)
    :ok = Polianka.Events.LiveOut.register()
    on_exit(fn -> :persistent_term.erase(:polianka_live_out) end)
    :ok = Server.send_message(id, "hi", cmd_id: "d1b")
    wait(fn -> types(c) == ~w(text_done turn_done) end)
    assert live_text(id) == "hello"
  end

  defp live_text(id) do
    receive do
      {:live, ^id, %{"ev" => "text_delta", "text" => t}} -> t <> live_text(id)
    after
      200 -> ""
    end
  end

  test "store down mid-turn: reading pauses, every event lands once and in order after it is back",
       %{id: id, store: store, db: db, h: h} = c do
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
    wait(fn -> (:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1)).sink_backlog == nil end)
  end

  test "a restart of the session while the store is down resumes after the committed seq",
       %{id: id, store: store, db: db, h: h} = c do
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

  test "a store that does not answer: the session waits 2 s per try and its mailbox stays small",
       %{id: id, store: store, h: h} = c do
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

  test "a store that does not answer: send_message keeps answering fast, the held events land in order after it",
       %{id: id, store: store, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hold on", cmd_id: "slow-1")
    wait(fn -> Server.info(id).status == :working end)
    tool(h, 1)
    wait(fn -> tool_ids(c) == ["c1"] end)
    pid = Process.whereis(store)
    :sys.suspend(pid)
    for i <- 2..4, do: tool(h, i)
    wait(fn -> Map.get(:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1), :sink_backlog) end)

    # the session retries every 0.2 to 2 s: while a try runs, the calls go on
    deadline = System.monotonic_time(:millisecond) + 3_500

    worst =
      Stream.iterate(1, &(&1 + 1))
      |> Enum.reduce_while(0, fn i, worst ->
        t0 = System.monotonic_time(:millisecond)
        :ok = Server.send_message(id, "q#{i}", cmd_id: "slow-q#{i}")
        ms = System.monotonic_time(:millisecond) - t0
        if System.monotonic_time(:millisecond) > deadline, do: {:halt, max(worst, ms)}, else: {:cont, max(worst, ms)}
      end)

    assert worst < 400
    :sys.resume(pid)
    wait(fn -> length(tool_ids(c)) == 4 end, 40_000)
    assert tool_ids(c) == ["c1", "c2", "c3", "c4"]
    wait(fn -> (:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1)).sink_backlog == nil end)
  end

  test "ring overflow while the store is down: resync_required, a full attach, events keep flowing", %{
    id: id,
    store: store,
    db: db,
    h: h,
    opts: opts,
    topic: topic
  } do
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

    wait(
      fn ->
        (p = GenServer.whereis(Server.via(id))) && p != pid &&
          try do
            Server.info(id).status
          rescue
            _ -> nil
          catch
            _, _ -> nil
          end == :idle
      end,
      40_000
    )

    assert Map.get(:sys.get_state(GenServer.whereis(Server.via(id))) |> elem(1), :jcode_seq) == nil
    tool(h, 41)
    wait(fn -> "c41" in tool_ids(c) end)
    assert tool_ids(c) |> Enum.uniq() == tool_ids(c)
    FakeHarness.stop(h)
  end
end
