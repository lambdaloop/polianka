defmodule Polianka.Edge.TopicEdgeTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.{Router, Runtime, TopicEdge}

  @moduletag :tmp_dir

  # the topics of one test run in their own node (supervisor, session table, env), as in production
  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"te_node_#{System.unique_integer([:positive])}"
    opts = [name: name, root: dir, edge: "e1", boot: false, hosts: false, watch_rows: false, root_watch_ms: 0]
    start_supervised!({Runtime, opts}, id: name)
    {:ok, rt: name}
  end

  test "family routing" do
    assert Router.family(%{"op" => "send"}) == :message
    assert Router.family("pause_all") == :autonomy
    assert Router.family("nope") == :unknown
    assert Router.topic_of(%{"topic" => "t"}) == "t"
    assert Router.enabled?(%{"topic" => "t-default"})
    refute Router.enabled?(%{"op" => "pause_all"})
  end

  test "run keeps order and survives a crashing fun", %{rt: rt} do
    t = "te-#{System.unique_integer([:positive])}"
    assert {:ok, 1} = TopicEdge.run_in(rt, t, fn -> 1 end)
    assert {:error, "boom"} = TopicEdge.run_in(rt, t, fn -> raise "boom" end)
    assert {:ok, 2} = TopicEdge.run_in(rt, t, fn -> 2 end)
  end

  test "a topic blocked in an io job does not delay another topic", %{rt: rt} do
    a = "ta-#{System.unique_integer([:positive])}"
    b = "tb-#{System.unique_integer([:positive])}"
    assert :ok = TopicEdge.io_in(rt, a, :slow, fn -> Process.sleep(10_000) end)
    assert :busy = TopicEdge.io_in(rt, a, :slow, fn -> :ok end)
    {us, r} = :timer.tc(fn -> TopicEdge.run_in(rt, b, fn -> :sent end) end)
    assert r == {:ok, :sent}
    assert us < 200_000
    assert {:ok, :quick} = TopicEdge.run_in(rt, a, fn -> :quick end)
  end

  test "killing one topic edge leaves another", %{rt: rt} do
    a = "ka-#{System.unique_integer([:positive])}"
    b = "kb-#{System.unique_integer([:positive])}"
    {:ok, _} = TopicEdge.run_in(rt, a, fn -> 1 end)
    {:ok, _} = TopicEdge.run_in(rt, b, fn -> 1 end)
    pb = TopicEdge.whereis(rt, b)
    pa = TopicEdge.whereis(rt, a)
    ref = Process.monitor(pa)
    Process.exit(pa, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    Process.sleep(50)
    assert TopicEdge.whereis(rt, b) == pb
    assert {:ok, 3} = TopicEdge.run_in(rt, a, fn -> 3 end)
  end

  test "harness impl defaults to jcode, fake wins" do
    assert Polianka.Harness.impl([]) == Polianka.Harness.Jcode
    assert Polianka.Harness.impl(harness: Foo) == Foo
    assert {:module, _} = Code.ensure_loaded(Polianka.Harness.Jcode)
  end

  test "a crash of A's edge leaves B's io job and queue untouched and A recovers with an empty io table", %{rt: rt} do
    a = "ca-#{System.unique_integer([:positive])}"
    b = "cb-#{System.unique_integer([:positive])}"
    assert :ok = TopicEdge.io_in(rt, a, :j, fn -> Process.sleep(5_000) end)
    assert :ok = TopicEdge.io_in(rt, b, :j, fn -> Process.sleep(300) end)
    pa = TopicEdge.whereis(rt, a)
    pb = TopicEdge.whereis(rt, b)
    ref = Process.monitor(pa)
    Process.exit(pa, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 1_000
    assert :busy = TopicEdge.io_in(rt, b, :j, fn -> :ok end)
    assert TopicEdge.whereis(rt, b) == pb
    assert :ok = TopicEdge.io_in(rt, a, :j, fn -> :ok end)
    assert TopicEdge.whereis(rt, a) != pa
  end

  @tag :bench
  test "bench: 200 topics x 50 runs finish within the budget", %{rt: rt} do
    topics = for i <- 1..200, do: "bn-#{System.unique_integer([:positive])}-#{i}"
    cnt = :counters.new(1, [])

    {us, _} =
      :timer.tc(fn ->
        topics
        |> Task.async_stream(
          fn t ->
            for n <- 1..50,
                do:
                  (
                    {:ok, ^n} = TopicEdge.run_in(rt, t, fn -> n end)
                    :counters.add(cnt, 1, 1)
                  )
          end,
          max_concurrency: 64,
          timeout: 60_000
        )
        |> Stream.run()
      end)

    assert :counters.get(cnt, 1) == 10_000
    IO.puts("bench topic_edge: 10000 runs in #{div(us, 1000)} ms")
    assert us < 20_000_000
  end
end
