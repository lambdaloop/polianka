defmodule Polianka.Topic.WarmerTest do
  # global :persistent_term key
  use ExUnit.Case, async: false
  alias Polianka.Topic.Warmer

  @quick [settle_ms: 0, gap_ms: 0, ready?: &__MODULE__.yes/0, busy?: &__MODULE__.no/0, running?: &__MODULE__.no/1]
  def yes, do: true
  def no, do: false
  def no(_), do: false

  defp flag, do: :counters.new(1, [])
  defp set(c), do: :counters.put(c, 1, 1)
  defp set?(c), do: :counters.get(c, 1) == 1

  test "defaults to one topic at a time" do
    {:ok, gauge} = Agent.start_link(fn -> {0, 0} end)

    start = fn _ ->
      Agent.update(gauge, fn {c, m} -> {c + 1, max(m, c + 1)} end)
      Process.sleep(5)
      Agent.update(gauge, fn {c, m} -> {c - 1, m} end)
      {:ok, self()}
    end

    Warmer.run(Keyword.merge(@quick, topics: Enum.map(1..6, &"t_c#{&1}"), start: start))
    assert {0, 1} = Agent.get(gauge, & &1)
    assert %{done: 6, total: 6} = Warmer.state()
  end

  test "B230: progress is a counter, so a warm-up publishes its state term only at start and end" do
    topics = Enum.map(1..40, &"t_p#{&1}")
    Warmer.run(Keyword.merge(@quick, topics: topics, start: fn _ -> {:ok, self()} end))
    assert %{done: 40, total: 40, finished_at: f, counter: nil} = Warmer.state()
    assert f != nil
    # nothing but the counter moved while running: the term holds a counter reference
    me = self()

    Warmer.run(
      Keyword.merge(@quick,
        topics: ["t_q1", "t_q2"],
        start: fn _ ->
          send(me, {:mid, :persistent_term.get({Warmer, :state}).done, Warmer.state().done})
          {:ok, self()}
        end
      )
    )

    assert_received {:mid, 0, 0}
    assert_received {:mid, 0, 1}
  end

  test "waits for boot to settle, then yields to demand and a slow store" do
    me = self()
    ready = flag()
    idle = flag()

    start = fn tid ->
      send(me, {:started, tid})
      {:ok, self()}
    end

    runner =
      Task.async(fn ->
        Warmer.run(
          Keyword.merge(@quick,
            topics: ["t_a", "t_b"],
            start: start,
            ready?: fn -> set?(ready) end,
            busy?: fn -> not set?(idle) end
          )
        )
      end)

    Process.sleep(150)
    assert %{finished_at: nil, total: nil} = Warmer.state()
    refute_received {:started, _}
    set(ready)
    # settled, but demand / store busy: still nothing started
    refute_receive {:started, _}, 300
    set(idle)
    assert_receive {:started, "t_a"}, 1_000
    assert_receive {:started, "t_b"}, 1_000
    Task.await(runner)
  end

  test "a busy store delays each start at most yield_max_ms" do
    me = self()

    start = fn tid ->
      send(me, {:started, tid})
      {:ok, self()}
    end

    t0 = System.monotonic_time(:millisecond)
    Warmer.run(Keyword.merge(@quick, topics: ["t_y"], start: start, busy?: &yes/0, yield_max_ms: 200))
    assert_received {:started, "t_y"}
    assert System.monotonic_time(:millisecond) - t0 >= 200
  end

  test "skips topics demand already started" do
    me = self()

    start = fn tid ->
      send(me, {:started, tid})
      {:ok, self()}
    end

    Warmer.run(Keyword.merge(@quick, topics: ["t_r1", "t_r2"], start: start, running?: &(&1 == "t_r1")))
    assert_received {:started, "t_r2"}
    refute_received {:started, "t_r1"}
    assert %{done: 2, total: 2} = Warmer.state()
  end

  test "recent_topics lists only topics written inside the warm window" do
    dir = Path.join(System.tmp_dir!(), "pe_warm_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :warm_window_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    old_cfg = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.merge(old_cfg || [], store_name: store))

    on_exit(fn ->
      if old_cfg,
        do: Application.put_env(:polianka, Polianka.Topic, old_cfg),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    ev = fn t, at ->
      %{
        "id" => "w#{t}",
        "node" => "n1",
        "type" => "post.created",
        "class" => "behavior",
        "origin" => "hub",
        "ts" => at,
        "received_at" => at,
        "payload" => %{"id" => "p", "node" => "n1", "takeaway" => "x", "text" => "x"}
      }
    end

    fresh = DateTime.utc_now() |> DateTime.to_iso8601()
    {:ok, _} = Polianka.EventStore.append(store, "t_fresh", [ev.("t_fresh", fresh)])
    {:ok, _} = Polianka.EventStore.append(store, "t_stale", [ev.("t_stale", "2026-01-01T00:00:00Z")])
    assert Warmer.recent_topics() == ["t_fresh"]
  end

  test "demand counter is zero when no start is in flight" do
    assert Polianka.Topic.demand() == 0
  end

  test "concurrency: 2 runs at most 2 topics at once and records progress" do
    me = self()
    {:ok, gauge} = Agent.start_link(fn -> {0, 0} end)
    tids = for i <- 1..7, do: "t_w#{i}"

    start = fn tid ->
      Agent.update(gauge, fn {c, m} -> {c + 1, max(m, c + 1)} end)
      send(me, {:started, tid, self()})
      receive do: (:go -> :ok)
      Agent.update(gauge, fn {c, m} -> {c - 1, m} end)
      {:ok, self()}
    end

    runner = Task.async(fn -> Warmer.run(Keyword.merge(@quick, topics: tids, start: start, concurrency: 2)) end)

    for k <- 1..7 do
      assert_receive {:started, _, pid}, 5_000
      st = Warmer.state()
      assert %{total: 7, finished_at: nil} = st
      assert st.done == k - 1 or st.done == k - 2
      assert Warmer.label() =~ ~r"^warming up \d/7$"
      send(pid, :go)
      # wait for the done counter to move before the next one
      wait_until(fn -> Warmer.state().done >= k end)
    end

    Task.await(runner)
    assert %{done: 7, total: 7, finished_at: f, started: s} = Warmer.state()
    assert is_integer(f) and f >= s
    assert Warmer.label() == nil
    assert {0, m} = Agent.get(gauge, & &1)
    assert m <= 2
  end

  defp wait_until(f, n \\ 1000) do
    cond do
      f.() ->
        :ok

      n == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(1)
        wait_until(f, n - 1)
    end
  end
end
