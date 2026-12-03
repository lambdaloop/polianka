defmodule Polianka.ExportViewShedTest do
  # Not async: one test suspends the BEAM's file server, which every other test would feel.
  use ExUnit.Case, async: false
  @moduletag :capture_log
  alias Polianka.ExportView

  defp rows(_topic, "topics"), do: {:ok, [%{"id" => "t", "name" => "jcode"}]}
  defp rows(_topic, "sessions"), do: {:ok, [%{"id" => "s1", "name" => "w"}]}
  defp rows(_topic, "reports"), do: {:ok, [%{"session" => "s1", "title" => "R"}]}
  defp rows(_topic, "ledger_entries"), do: {:ok, [%{"id" => "L", "type" => "fact", "text" => "x"}]}
  defp rows(_topic, _), do: {:ok, []}

  setup do
    on_exit(fn -> Polianka.Config.delete_test(:render_timeout_ms) end)
  end

  @tag :tmp_dir
  test "renders run one at a time; the rest wait in a deduplicated queue", %{tmp_dir: dir} do
    me = self()
    gate = :atomics.new(1, [])

    rows = fn topic, t ->
      if t == "topics" do
        send(me, {:started, topic})
        Polianka.TestWait.until(fn -> :atomics.get(gate, 1) == 1 end, 10_000)
      end

      rows(topic, t)
    end

    {:ok, pid} = ExportView.start_link(name: :ev_shed, dir: dir, subscribe: false, debounce_ms: 600_000, rows: rows)
    for t <- ["a", "b", "c", "b", "c", "a"], do: send(pid, {:render, t})
    assert_receive {:started, "a"}, 5_000
    assert %{running: ["a"], queue: ["b", "c"]} = ExportView.info(pid)
    refute_received {:started, "b"}

    :atomics.put(gate, 1, 1)
    assert_receive {:started, "b"}, 5_000
    assert_receive {:started, "c"}, 5_000
    # "a" was asked for again while it ran, so it renders once more, then the queue is empty
    Polianka.TestWait.until(fn -> match?(%{running: [], queue: []}, ExportView.info(pid)) end, 10_000)
    for t <- ["a", "b", "c"], do: assert(File.exists?(Path.join(dir, "#{t}/README.md")), t)
  end

  @tag :tmp_dir
  test "a timed out render backs the topic off and a success resets it", %{tmp_dir: dir} do
    me = self()
    hang = :atomics.new(1, [])
    :atomics.put(hang, 1, 1)

    rows = fn topic, t ->
      if t == "topics" do
        send(me, {:started, self()})
        if :atomics.get(hang, 1) == 1, do: Process.sleep(:infinity)
      end

      rows(topic, t)
    end

    Polianka.Config.put_test(:render_timeout_ms, 100)
    {:ok, pid} = ExportView.start_link(name: :ev_backoff, dir: dir, subscribe: false, debounce_ms: 50, rows: rows)
    send(pid, {:render, "t"})
    assert_receive {:started, task}, 5_000
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 5_000
    Polianka.TestWait.until(fn -> match?(%{running: [], backoff: %{"t" => 100}}, ExportView.info(pid)) end, 5_000)

    # an append now waits the backed-off delay (100 ms), not the 50 ms debounce
    send(pid, {:appended, "t", []})
    %{timers: timers} = :sys.get_state(pid)
    assert Map.has_key?(timers, "t")

    :atomics.put(hang, 1, 0)
    Polianka.Config.delete_test(:render_timeout_ms)
    send(pid, {:render, "t"})
    Polianka.TestWait.until(fn -> File.exists?(Path.join(dir, "jcode/README.md")) end, 30_000)
    Polianka.TestWait.until(fn -> match?(%{backoff: b} when b == %{}, ExportView.info(pid)) end, 5_000)
  end

  @tag :tmp_dir
  test "a render and its on-demand export finish while the BEAM file server is stopped", %{tmp_dir: dir} do
    fs = Process.whereis(:file_server_2)
    true = :erlang.suspend_process(fs)

    try do
      # nothing in the render path may touch `File.*`: it would wait for the file server for ever
      task = Task.async(fn -> ExportView.render_topic(dir, "t", &rows/2) end)
      assert {:ok, written} = Task.await(task, 10_000)
      assert "README.md" in written and "ledger.md" in written
      assert {:ok, []} = Task.await(Task.async(fn -> ExportView.render_topic(dir, "t", &rows/2) end), 10_000)
    after
      true = :erlang.resume_process(fs)
    end

    assert File.read!(Path.join(dir, "jcode/ledger.md")) =~ "x [L]"
  end
end
