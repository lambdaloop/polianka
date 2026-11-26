defmodule Polianka.Topic.CellTest do
  use ExUnit.Case, async: false
  alias Polianka.Commands.Queue
  alias Polianka.{EventStore, Topic}

  @store :cell_test_store

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub),
      do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    dir = Path.join(System.tmp_dir!(), "pe_cell_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    opts = [
      path: Path.join(dir, "core.db"),
      name: @store,
      segment_ms: :off,
      disk_ms: :off,
      backup_hour: :off
    ]

    start_supervised!({EventStore, opts})
    prev = Application.get_env(:polianka, Polianka.Topic)

    cfg = [
      store: EventStore,
      store_name: @store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    ]

    Application.put_env(:polianka, Polianka.Topic, cfg)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:polianka, Polianka.Topic, prev),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    :ok
  end

  defp cell_of(server) do
    Enum.find_value(DynamicSupervisor.which_children(Polianka.Topics), fn {_, sup, _, _} ->
      if is_pid(sup) and
           Enum.any?(Supervisor.which_children(sup), fn {_, p, _, _} -> p == server end), do: sup
    end)
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() -> true
      n == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && eventually(f, n - 1)
    end
  end

  test "killing one cell's Topic.Server leaves other cells alone and serves again within 1 s" do
    n = System.unique_integer([:positive])
    {a, b} = {"cell_a#{n}", "cell_b#{n}"}

    for t <- [a, b],
        do:
          (
            {:ok, _} = Topic.ensure_started(t)
            {:ok, _} = Topic.append(t, [%{"type" => "report.updated", "payload" => %{"n" => 1}}])
          )

    {sa, sb} = {Topic.whereis(a), Topic.whereis(b)}
    {ca, cb} = {cell_of(sa), cell_of(sb)}
    assert is_pid(ca) and is_pid(cb) and ca != cb

    t0 = System.monotonic_time(:millisecond)
    Process.exit(sa, :kill)
    eventually(fn -> Topic.whereis(a) not in [nil, sa] end)
    assert {:ok, %{seq: 1}} = Topic.info(a)
    assert System.monotonic_time(:millisecond) - t0 < 1_000
    assert Topic.whereis(b) == sb and cell_of(sb) == cb and cell_of(Topic.whereis(a)) == ca
  end

  test "the command queue is a cell child: a server crash keeps its pid, a cell stop removes it" do
    t = "cell_q#{System.unique_integer([:positive])}"
    {:ok, server} = Topic.ensure_started(t)
    q = Queue.whereis(t)
    assert is_pid(q)
    assert Enum.any?(Supervisor.which_children(cell_of(server)), fn {_, p, _, _} -> p == q end)
    Process.exit(server, :kill)
    eventually(fn -> Topic.whereis(t) not in [nil, server] end)
    assert Queue.whereis(t) == q
    :ok = GenServer.stop(Topic.whereis(t))
    eventually(fn -> Queue.whereis(t) == nil end)
  end

  test "one cell blocked for 2 s does not slow the 29 others (I11: p99 under 300 ms)" do
    n = System.unique_integer([:positive])
    tids = for i <- 1..30, do: "cell_l#{n}_#{i}"
    for t <- tids, do: {:ok, _} = Topic.ensure_started(t)
    [slow | rest] = tids
    slow_pid = Topic.whereis(slow)
    # a fold that takes 2 s inside the slow server
    Task.start(fn ->
      :sys.replace_state(slow_pid, fn st -> Process.sleep(2_000) && st end, 5_000)
    end)

    Process.sleep(50)

    t_end = System.monotonic_time(:millisecond) + 1_800

    lat =
      Stream.repeatedly(fn ->
        t0 = System.monotonic_time(:microsecond)

        for t <- rest,
            do:
              {:ok, _} =
                Topic.append(t, [%{"type" => "report.updated", "payload" => %{"n" => 1}}])

        (System.monotonic_time(:microsecond) - t0) / 1000 / length(rest)
      end)
      |> Enum.take_while(fn _ -> System.monotonic_time(:millisecond) < t_end end)
      |> Enum.sort()

    assert length(lat) > 3
    p99 = Enum.at(lat, min(length(lat) - 1, trunc(length(lat) * 0.99)))

    IO.puts(
      "slow cell blocked 2 s: other cells append p99 #{Float.round(p99, 2)} ms over #{length(lat)} rounds of 29"
    )

    assert p99 < 300
    # the slow one answers again afterwards and is the same pid
    assert {:ok, _} = Topic.info(slow)
    assert Topic.whereis(slow) == slow_pid
  end
end
