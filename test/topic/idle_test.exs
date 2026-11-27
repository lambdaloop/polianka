defmodule Polianka.Topic.IdleTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Topic}
  alias Polianka.Topic.Idle

  @store :idle_test_store

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_idle_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    opts = [path: Path.join(dir, "core.db"), name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, opts})
    prev = Application.get_env(:polianka, Polianka.Topic)
    cfg = [store: EventStore, store_name: @store, projection: Polianka.Projection, blobs: Polianka.Blobs]
    Application.put_env(:polianka, Polianka.Topic, cfg)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:polianka, Polianka.Topic, prev),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    :ok
  end

  setup do
    Application.put_env(:polianka, :topic_idle_tick_ms, 20)
    Application.put_env(:polianka, :hibernate_after_ms, 60)
    Application.put_env(:polianka, :topic_idle_stop_ms, 200)
    :persistent_term.put({Polianka.Flags, :topic_idle_stop}, %{default: true, topics: MapSet.new()})

    on_exit(fn ->
      for k <- [:topic_idle_tick_ms, :hibernate_after_ms, :topic_idle_stop_ms], do: Application.delete_env(:polianka, k)
      :persistent_term.erase({Polianka.Flags, :topic_idle_stop})
    end)

    {:ok, t: "idle_#{System.unique_integer([:positive])}"}
  end

  defp eventually(f, n \\ 150) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(20) && eventually(f, n - 1)
    end
  end

  defp seed(t) do
    {:ok, _} = Topic.ensure_started(t)
    evs = for n <- 1..20, do: %{"type" => "report.updated", "payload" => %{"n" => n}}
    {:ok, _} = Topic.append(t, evs)
  end

  test "a topic with no holder stops after the idle time and comes back with identical rows", %{t: t} do
    seed(t)
    {:ok, before_info} = Topic.info(t)
    {:ok, rows} = Topic.rows(t, "reports")
    assert eventually(fn -> Topic.whereis(t) == nil end)

    {:ok, _} = Topic.ensure_started(t)
    assert {:ok, ^rows} = Topic.rows(t, "reports")
    assert {:ok, %{seq: seq}} = Topic.info(t)
    assert seq == before_info.seq
  end

  test "a subscriber keeps the topic alive", %{t: t} do
    seed(t)
    pid = Topic.whereis(t)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)
    refute eventually(fn -> Topic.whereis(t) != pid end, 25)
    assert Idle.external_holders(t) == [:subscriber]
    Phoenix.PubSub.unsubscribe(Polianka.PubSub, "topic:" <> t)
    assert eventually(fn -> Topic.whereis(t) == nil end)
  end

  test "with the flag off nothing stops", %{t: t} do
    :persistent_term.put({Polianka.Flags, :topic_idle_stop}, %{default: false, topics: MapSet.new()})
    seed(t)
    pid = Topic.whereis(t)
    refute eventually(fn -> Topic.whereis(t) != pid end, 25)
  end

  test "server holders: parked tool, waiter, unfinished command" do
    base = %{tools: Polianka.Topic.Tools.new(), waiters: %{}, commands: %{}, native: nil}
    assert Idle.server_holders(base) == []
    assert Idle.server_holders(%{base | waiters: %{"c" => [{self(), make_ref()}]}}) == [:waiter]
    assert Idle.server_holders(%{base | commands: %{"c" => %{"status" => "sent"}}}) == [:open_command]
    assert Idle.server_holders(%{base | commands: %{"c" => %{"status" => "queued"}}}) == [:open_command]
    assert Idle.server_holders(%{base | commands: %{"c" => %{"status" => "ok"}}}) == []
    assert Idle.server_holders(%{base | tools: %{base.tools | parked: %{1 => :x}}}) == [:parked_tool]
    assert {:reply, {:busy, [:waiter]}, _} = Idle.server_stop(%{base | waiters: %{"c" => [{self(), make_ref()}]}})
    assert {:stop, :normal, :stopped, _} = Idle.server_stop(base)
  end

  test "an idle server's heap is compacted and it still answers", %{t: t} do
    Application.put_env(:polianka, :topic_idle_stop_ms, 600_000)
    seed(t)
    pid = Topic.whereis(t)
    for _ <- 1..30, do: Topic.rows(t, "reports")

    assert eventually(fn ->
             match?(
               {:current_function, {m, f, _}} when {m, f} in [{:erlang, :hibernate}, {:gen_server, :loop_hibernate}],
               Process.info(pid, :current_function)
             )
           end)

    assert {:ok, %{}} = Topic.info(t)
    assert Process.alive?(pid)
  end

  test "a server that ends normally takes the writer and the queue of its cell with it", %{t: t} do
    # the watcher is out of the way (long idle time, suspended): only the supervisor can end the cell
    Application.put_env(:polianka, :topic_idle_stop_ms, 600_000)
    seed(t)
    server = Topic.whereis(t)
    writer = Topic.Writer.whereis(t)
    queue = Polianka.Commands.Queue.whereis(t)
    assert is_pid(writer) and is_pid(queue)
    [cell | _] = Process.info(server, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")
    {_, idle, _, _} = cell |> Supervisor.which_children() |> List.keyfind(Polianka.Topic.Cell.Idle, 0)
    :sys.suspend(idle)

    refs = for pid <- [server, writer, queue, cell], do: Process.monitor(pid)
    GenServer.stop(server, :normal)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 2_000)
    assert Topic.Writer.whereis(t) == nil
    assert Topic.whereis(t) == nil
  end
end
