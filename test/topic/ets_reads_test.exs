defmodule Polianka.Topic.EtsReadsTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Parity, Projection, Topic}
  alias Polianka.Topic.Tables
  alias Polianka.Topic.Tables.Heir
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_ets_reads")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"ets_reads_store_#{System.unique_integer([:positive])}"

    {:ok, _} =
      start_supervised(
        {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )

    # the core supervisor owns the heir and the tables as permanent children: take them out of its tree for this
    # test (it would restart them under start_supervised!), and give them back once the test's copies are gone
    core = Process.whereis(Polianka.Core.Supervisor)
    for m <- [Tables, Heir], do: stop_core_child(core, m)
    start_supervised!(Heir)
    start_supervised!({Tables, nil})
    saved = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(saved, :store_name, name))

    on_exit(fn ->
      Application.put_env(:polianka, Polianka.Topic, saved)

      if core && Process.alive?(core) do
        Polianka.TestWait.until(fn -> Process.whereis(Tables) == nil and Process.whereis(Heir) == nil end, 5_000)
        for m <- [Heir, Tables], do: Supervisor.restart_child(core, m)
      end
    end)

    {:ok, store: name}
  end

  defp stop_core_child(nil, m) do
    if pid = Process.whereis(m), do: GenServer.stop(pid, :normal)
  end

  defp stop_core_child(core, m), do: Supervisor.terminate_child(core, m)

  test "Topic.rows/slim_rows/row read the tables: equal the projection and survive a suspended server", %{store: store} do
    topic = "t_er_#{System.unique_integer([:positive])}"

    for {t, e} <- Parity.events(:small),
        t == Parity.topic_a(),
        do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)

    {:ok, _} = Topic.ensure_started(topic)
    {:ok, st} = Topic.projection_state(topic)
    assert Polianka.TestWait.until(fn -> Tables.ready?(topic) end, 5_000)

    for t <- Projection.tables(), do: assert(Topic.rows(topic, t) == {:ok, Projection.rows(st, t)}, "table #{t}")
    assert {:ok, slim} = Topic.slim_rows(topic, "sessions")
    refute Enum.any?(slim, &Map.has_key?(&1, "effective_access"))

    [s | _] = Projection.rows(st, "sessions")
    assert Topic.row(topic, "sessions", s["id"]) == {:ok, s}
    assert Topic.row(topic, "sessions", "nope") == {:ok, nil}

    pid = Topic.whereis(topic)
    :sys.suspend(pid)
    assert {:ok, _} = Topic.rows(topic, "sessions", 100)
    :sys.resume(pid)
  end

  test "page reads of a topic answer from the tables while the EventStore is blocked for 2 s", %{store: store} do
    topic = "t_er_slow_#{System.unique_integer([:positive])}"

    for {t, e} <- Parity.events(:small),
        t == Parity.topic_a(),
        do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)

    {:ok, _} = Topic.ensure_started(topic)
    {:ok, _} = Topic.projection_state(topic)
    assert Polianka.TestWait.until(fn -> Tables.ready?(topic) end, 5_000)
    {:ok, [s | _]} = Topic.rows(topic, "sessions")

    # the store (and the topic server) are stuck for 2 s: the reads LiveViews do never touch either of them
    store_pid = Process.whereis(store)
    Task.start(fn -> :sys.replace_state(store_pid, fn st -> Process.sleep(2_000) && st end, 5_000) end)
    pid = Topic.whereis(topic)
    :sys.suspend(pid)
    Process.sleep(50)

    {us, results} =
      :timer.tc(fn ->
        [
          PoliankaWeb.Components.Data.read(:topic, [topic, [slim: true]]),
          PoliankaWeb.Read.Timeline.cards(s["id"], topic, true),
          Topic.rows(topic, "sessions", 100),
          Topic.row(topic, "sessions", s["id"])
        ]
      end)

    :sys.resume(pid)
    assert us < 500_000, "reads took #{div(us, 1000)} ms while the store was blocked"
    assert {:ok, _} = Topic.rows(topic, "sessions")
    assert length(results) == 4
  end

  defp feed(store, topic, events) do
    for {t, e} <- events, t == Parity.topic_a(), do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)
  end

  defp restarted(old), do: Polianka.TestWait.until(fn -> (p = Process.whereis(Tables)) && p != old end, 5_000)

  test "a tables owner that crashes leaves the rows readable and the server folding on the same tables", %{store: store} do
    topic = "t_er_own_#{System.unique_integer([:positive])}"
    {first, rest} = Parity.events(:small) |> Enum.split(div(length(Parity.events(:small)), 2))
    feed(store, topic, first)

    {:ok, _} = Topic.ensure_started(topic)
    {:ok, before} = Topic.rows(topic, "sessions")
    seq = Tables.seq(topic)
    pid = Topic.whereis(topic)
    ref = Process.monitor(pid)
    owner = Process.whereis(Tables)

    Process.exit(owner, :kill)
    assert restarted(owner)

    # no restore: the very same server and the very same rows, the new owner took the tables back from the heir
    refute_receive {:DOWN, ^ref, :process, ^pid, _}, 300
    assert Tables.intact?(topic)
    assert Topic.rows(topic, "sessions") == {:ok, before}
    assert :ets.info(Tables.handle(topic), :owner) == Process.whereis(Tables)
    assert Topic.whereis(topic) == pid

    # and it keeps folding
    for {_, e} <- Enum.filter(rest, fn {t, _} -> t == Parity.topic_a() end), do: {:ok, _} = Topic.append(topic, [e])
    assert Polianka.TestWait.until(fn -> Tables.seq(topic) > seq end, 5_000)
    assert Topic.whereis(topic) == pid
    assert {:ok, _} = Topic.projection_state(topic)
  end

  test "an owner that crashes twice in a row still keeps the tables", %{store: store} do
    topic = "t_er_own2_#{System.unique_integer([:positive])}"
    feed(store, topic, Parity.events(:small))
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, before} = Topic.rows(topic, "sessions")

    for _ <- 1..2 do
      owner = Process.whereis(Tables)
      Process.exit(owner, :kill)
      assert restarted(owner)
    end

    assert Topic.rows(topic, "sessions") == {:ok, before}
    assert Tables.ready?(topic)
  end

  test "a heir that dies is replaced and named on the tables again", %{store: store} do
    topic = "t_er_heir_#{System.unique_integer([:positive])}"
    feed(store, topic, Parity.events(:small))
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, before} = Topic.rows(topic, "sessions")
    pid = Topic.whereis(topic)
    ref = Process.monitor(pid)

    # the test's supervisor restarts the heir (the core supervisor does in production)
    old_heir = Heir.pid()
    Process.exit(old_heir, :kill)
    assert Polianka.TestWait.until(fn -> (h = Heir.pid()) && h != old_heir end, 5_000)
    refute_receive {:DOWN, ^ref, :process, ^pid, _}, 300
    assert Tables.intact?(topic)
    assert Polianka.TestWait.until(fn -> :ets.info(Tables.handle(topic), :heir) == Heir.pid() end, 5_000)

    # the new heir really takes over: an owner crash after the heir's replacement still keeps the tables
    owner = Process.whereis(Tables)
    Process.exit(owner, :kill)
    assert restarted(owner)
    refute_receive {:DOWN, ^ref, :process, ^pid, _}, 300
    assert Topic.rows(topic, "sessions") == {:ok, before}
  end

  test "an owner that dies with no heir loses the tables and the server restores on the new ones", %{store: store} do
    topic = "t_er_noheir_#{System.unique_integer([:positive])}"
    feed(store, topic, Parity.events(:small))
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, before} = Topic.rows(topic, "sessions")
    pid = Topic.whereis(topic)
    ref = Process.monitor(pid)

    :ok = stop_supervised(Heir)
    # the server saw the heir go, found the tables intact and now watches the owner itself
    assert {:ok, _} = Topic.info(topic)
    owner = Process.whereis(Tables)
    Process.exit(owner, :kill)
    assert restarted(owner)
    assert_receive {:DOWN, ^ref, :process, ^pid, :tables_restarted}, 5_000

    assert {:ok, _} = Topic.ensure_started(topic)
    assert Polianka.TestWait.until(fn -> Tables.ready?(topic) end, 5_000)
    assert Topic.rows(topic, "sessions") == {:ok, before}
  end

  test "a topic that does not exist answers {:error, :no_topic}" do
    assert Topic.rows("t_er_none_#{System.unique_integer([:positive])}", "sessions") == {:error, :no_topic}
    assert Topic.projection_state("t_er_none_#{System.unique_integer([:positive])}") == {:error, :no_topic}
  end

  test "projection_state is a table handle that answers while the server is suspended", %{store: store} do
    topic = "t_er_proj_#{System.unique_integer([:positive])}"

    for {t, e} <- Parity.events(:small),
        t == Parity.topic_a(),
        do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)

    {:ok, _} = Topic.ensure_started(topic)
    {:ok, _} = Topic.info(topic)
    pid = Topic.whereis(topic)
    :sys.suspend(pid)
    {:ok, st} = Topic.projection_state(topic, 100)
    :sys.resume(pid)

    for t <- Projection.tables(), do: assert({:ok, Projection.rows(st, t)} == Tables.rows(topic, t), "table #{t}")
  end

  # pending_fix: the heir start can race the core restart under load (heir.ex)
  @tag :pending_fix
  test "a supervised heir takes over from a standalone one instead of failing to start the core" do
    stop_supervised!(Tables)
    stop_supervised!(Heir)
    standalone = Heir.ensure()
    assert is_pid(standalone)

    supervised = start_supervised!(Heir)
    refute supervised == standalone
    refute Process.alive?(standalone)
    assert Heir.pid() == supervised
  end
end
