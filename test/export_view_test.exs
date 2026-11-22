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
    "results" => [%{"id" => "r_1", "node" => "s1", "claim" => "p99 0.07 ms", "key" => 1, "created_at" => "2026-11-21T20:00:00Z"}],
    "reports" => [%{"session" => "s1", "title" => "Spike", "result" => "all pass"}],
    "report_blocks" => [%{"session" => "s1", "kind" => "text", "pos" => 1, "body" => ~s({"title":"Why","md":"because"})}]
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
    rows = fn topic, t -> (t == "topics" && send(me, {:rendered, topic})); rows(topic, t) end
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
    assert wait_until(fn -> :sys.get_state(pid).running == %{} end)
    refute_received {:rendered, _}
    assert File.exists?(Path.join(dir, "jcode/README.md"))
  end

  defp wait_until(f, n \\ 200) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(25); wait_until(f, n - 1)
    end
  end
end
