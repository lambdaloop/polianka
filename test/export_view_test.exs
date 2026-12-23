defmodule Polianka.ExportViewTest do
  use ExUnit.Case, async: true
  alias Polianka.ExportView

  @tables %{
    "topics" => [%{"id" => "t1", "name" => "jcode", "title" => "jcode work"}],
    "sessions" => [%{"id" => "s1", "name" => "worker-a"}],
    "ledger_entries" => [
      %{"id" => "L-1", "type" => "fact", "text" => "Restart takes 74 s\nmore", "pinned" => 1},
      %{"id" => "L-2", "type" => "fact", "text" => "old", "status" => "superseded"}
    ],
    "results" => [
      %{"id" => "r_1", "node" => "s1", "claim" => "p99 0.07 ms", "key" => 1, "created_at" => "2026-11-21T20:00:00Z"}
    ],
    "reports" => [%{"session" => "s1", "title" => "Spike", "result" => "all pass"}],
    "report_blocks" => [
      %{"session" => "s1", "kind" => "text", "pos" => 1, "body" => ~s({"title":"Why","md":"because"})}
    ]
  }

  defp rows(_topic, t), do: {:ok, Map.get(@tables, t, [])}

  @tag :tmp_dir
  test "writes ledger, results and reports; rewrites only on change", %{tmp_dir: dir} do
    assert {:ok, written} = ExportView.render_topic(dir, "t1", &rows/2)
    assert Enum.sort(written) == ["README.md", "ledger.md", "reports/worker-a.md", "results.md"]
    ledger = File.read!(Path.join(dir, "jcode/ledger.md"))
    assert ledger =~ "- Restart takes 74 s [L-1] (pinned)" and not (ledger =~ "old")
    assert File.read!(Path.join(dir, "jcode/results.md")) =~ "worker-a · proposed **key**: p99 0.07 ms [r_1]"
    rep = File.read!(Path.join(dir, "jcode/reports/worker-a.md"))
    assert rep =~ "# Spike" and rep =~ "**Result:** all pass" and rep =~ "## Why\n\nbecause"
    assert {:ok, []} = ExportView.render_topic(dir, "t1", &rows/2)
  end

  @tag :tmp_dir
  test "appends are debounced into one render per topic", %{tmp_dir: dir} do
    me = self()

    rows = fn topic, t ->
      t == "topics" && send(me, {:rendered, topic})
      rows(topic, t)
    end

    # A debounce far longer than the test: the timer never fires on its own, so the check is the
    # state (one pending timer for five appends), not wall-clock timing under suite load.
    {:ok, pid} = ExportView.start_link(name: :ev_test, dir: dir, subscribe: false, debounce_ms: 600_000, rows: rows)
    for _ <- 1..5, do: send(pid, {:appended, "t1", []})
    assert %{timers: timers} = :sys.get_state(pid)
    assert Map.keys(timers) == ["t1"]
    send(pid, {:render, "t1"})
    assert_receive {:rendered, "t1"}, 10_000
    assert %{timers: t2} = :sys.get_state(pid)
    assert t2 == %{}
    # the render task is bounded by ExportView's own 20 s @render_timeout, so wait as long as that
    Polianka.TestWait.until(fn -> :sys.get_state(pid).running == %{} end, 20_000)
    refute_received {:rendered, _}
    assert File.exists?(Path.join(dir, "jcode/README.md"))
  end

  @tag :tmp_dir
  test "B127: same-named sessions keep separate reports and stale files are pruned", %{tmp_dir: dir} do
    tables = %{
      @tables
      | "sessions" => [%{"id" => "s1", "name" => "worker"}, %{"id" => "s2", "name" => "worker"}],
        "reports" => [%{"session" => "s1", "title" => "One"}, %{"session" => "s2", "title" => "Two"}]
    }

    rows = fn _topic, t -> {:ok, Map.get(tables, t, [])} end
    assert {:ok, written} = ExportView.render_topic(dir, "t1", rows)
    assert "reports/worker-s1.md" in written and "reports/worker-s2.md" in written
    assert File.read!(Path.join(dir, "jcode/reports/worker-s1.md")) =~ "# One"
    assert File.read!(Path.join(dir, "jcode/reports/worker-s2.md")) =~ "# Two"

    # one report disappears: its file goes, the other stays
    gone = %{tables | "reports" => [%{"session" => "s1", "title" => "One"}]}
    assert {:ok, _} = ExportView.render_topic(dir, "t1", fn _t, t -> {:ok, Map.get(gone, t, [])} end)
    refute File.exists?(Path.join(dir, "jcode/reports/worker-s2.md"))
    assert File.exists?(Path.join(dir, "jcode/reports/worker.md"))
    refute File.exists?(Path.join(dir, "jcode/reports/worker-s1.md"))
  end

  @tag :tmp_dir
  test "B126: a render that hangs is stopped at its timeout and the topic renders again", %{tmp_dir: dir} do
    me = self()

    rows = fn topic, t ->
      if t == "topics" do
        send(me, {:started, self()})
        if Process.get(:hang) != false and :persistent_term.get({__MODULE__, :hang}, true), do: Process.sleep(:infinity)
      end

      rows(topic, t)
    end

    :persistent_term.put({__MODULE__, :hang}, true)
    Polianka.Config.put_test(:render_timeout_ms, 100)
    {:ok, pid} = ExportView.start_link(name: :ev_hang, dir: dir, subscribe: false, debounce_ms: 600_000, rows: rows)
    send(pid, {:render, "t1"})
    assert_receive {:started, task}, 5_000
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 5_000
    Polianka.TestWait.until(fn -> :sys.get_state(pid).running == %{} end, 5_000)

    :persistent_term.put({__MODULE__, :hang}, false)
    # the 100 ms timeout above is for the hanging render only; the recovery render gets the default (under load it
    # can take longer than 100 ms, so it timed out again and the README never appeared)
    Polianka.Config.delete_test(:render_timeout_ms)
    send(pid, {:render, "t1"})
    assert_receive {:started, _}, 5_000
    Polianka.TestWait.until(fn -> File.exists?(Path.join(dir, "jcode/README.md")) end, 30_000)
    :persistent_term.erase({__MODULE__, :hang})
  end

  @tag :tmp_dir
  test "export/2 of a slow topic does not block the server or exports of other topics", %{tmp_dir: dir} do
    me = self()

    rows = fn topic, t ->
      if t == "topics" and topic == "slow" do
        send(me, {:started, self()})
        Process.sleep(:infinity)
      end

      rows(topic, t)
    end

    Polianka.Config.put_test(:render_timeout_ms, 3_000)
    on_exit(fn -> Polianka.Config.delete_test(:render_timeout_ms) end)
    {:ok, pid} = ExportView.start_link(name: :ev_conc, dir: dir, subscribe: false, debounce_ms: 600_000, rows: rows)
    slow = Task.async(fn -> ExportView.export("slow", pid) end)
    assert_receive {:started, _}, 5_000

    # the server answers while the slow render is still running, and another topic exports meanwhile
    assert %{running: %{}} = :sys.get_state(pid, 1_000)
    assert {:ok, _} = ExportView.export("t1", pid)
    assert Task.yield(slow, 0) == nil
    assert {:error, :timeout} = Task.await(slow, 10_000)
  end

  @tag :tmp_dir
  test "a topic whose render timed out waits its backoff before it renders again", %{tmp_dir: dir} do
    me = self()

    rows = fn topic, t ->
      if t == "topics" do
        send(me, {:started, self()})
        Process.sleep(:infinity)
      end

      rows(topic, t)
    end

    Polianka.Config.put_test(:render_timeout_ms, 100)
    on_exit(fn -> Polianka.Config.delete_test(:render_timeout_ms) end)
    {:ok, pid} = ExportView.start_link(name: :ev_backoff, dir: dir, subscribe: false, debounce_ms: 600_000, rows: rows)
    send(pid, {:render, "t1"})
    assert_receive {:started, task}, 5_000
    # an append during the render marks the topic to render again once it ends
    send(pid, {:render, "t1"})
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 5_000
    Polianka.TestWait.until(fn -> :sys.get_state(pid).running == %{} end, 5_000)

    # not re-rendered at once: it waits its backoff on a timer
    refute_receive {:started, _}, 500
    st = :sys.get_state(pid)
    assert st.queue == []
    assert is_reference(st.timers["t1"])
    assert st.backoff["t1"] > 0
  end
end
