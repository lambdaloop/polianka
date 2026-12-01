defmodule PoliankaWeb.JobsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Phoenix.Component, only: [sigil_H: 2]
  alias PoliankaWeb.Read.Jobs
  alias PoliankaWeb.Components.Jobs, as: JC

  @now 1_800_000_000
  defp iso(t), do: t |> DateTime.from_unix!() |> DateTime.to_iso8601()

  @sessions [
    %{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running"},
    %{"id" => "n2", "name" => "gone", "topic" => "t1", "status" => "stopped"}
  ]

  defp watches,
    do: [
      %{"id" => "w1", "owner" => "n1", "name" => "train", "state" => "armed", "pct" => 42.4},
      %{
        "id" => "w2",
        "owner" => "n1",
        "name" => "old",
        "state" => "done",
        "ended_at" => iso(@now - 10)
      }
    ]

  defp subs,
    do: [
      %{
        "id" => "swarm:abc",
        "node" => "n1",
        "kind" => "agent",
        "name" => "worker-1",
        "status" => "running",
        "task" => "fix the bug\nmore",
        "started_at" => iso(@now - 125),
        "cost_usd" => 0.5
      },
      %{
        "id" => "bg:7",
        "node" => "n1",
        "kind" => "task",
        "name" => "pytest",
        "status" => "running"
      },
      %{
        "id" => "swarm:old",
        "node" => "n1",
        "kind" => "agent",
        "name" => "done-w",
        "status" => "done"
      },
      %{
        "id" => "swarm:del",
        "node" => "n1",
        "kind" => "agent",
        "name" => "del",
        "status" => "running",
        "deleted" => 1
      },
      %{
        "id" => "swarm:x",
        "node" => "n2",
        "kind" => "agent",
        "name" => "orphan",
        "status" => "running"
      }
    ]

  test "badge counts live watch + swarm worker + bg task, not ended/deleted/ended-session rows" do
    b = Jobs.badges(@sessions, true, watches(), subs(), @now)
    assert Map.keys(b) == ["n1"]
    %{n: 3, head: head, tip: tip} = b["n1"]
    assert head == "1 watch, 1 sub-agent, 1 bg task running"
    assert tip =~ "⧗ train — running 42%"
    assert tip =~ "⧗ worker-1 — running"
    assert tip =~ "⧗ pytest — running"
    refute tip =~ "done-w"
    refute tip =~ "old"
  end

  test "pi sub-agent row silent for a day is not live, a quiet swarm worker still is" do
    pi = %{
      "id" => "01a1e5ff",
      "node" => "n1",
      "kind" => "agent",
      "name" => "reader",
      "status" => "running",
      "started_at" => iso(@now - 3 * 86_400),
      "last_activity_at" => iso(@now - 2 * 86_400)
    }

    fresh = %{pi | "id" => "01b", "last_activity_at" => iso(@now - 60)}
    sw = %{pi | "id" => "swarm:q"}
    assert %{"live" => false, "dot" => "stale"} = Jobs.sub(pi, true, @now)
    assert %{"live" => true} = Jobs.sub(fresh, true, @now)
    assert %{"live" => true} = Jobs.sub(sw, true, @now)
    assert Jobs.badges(@sessions, true, [], [pi, fresh, sw], @now)["n1"].n == 2
  end

  test "offline topic runs nothing, an idle worker alone shows no badge" do
    assert Jobs.badges(@sessions, false, [], subs(), @now) == %{}
    s = [%{"id" => "i", "node" => "n1", "kind" => "agent", "name" => "w", "status" => "idle"}]
    assert Jobs.badges(@sessions, true, [], s, @now) == %{}
  end

  test "tooltip folds after 8 lines" do
    s =
      for i <- 1..12,
          do: %{
            "id" => "s#{i}",
            "node" => "n1",
            "kind" => "agent",
            "name" => "a#{i}",
            "status" => "running"
          }

    tip = Jobs.badges(@sessions, true, [], s, @now)["n1"].tip
    assert tip =~ "12 sub-agents running"
    assert tip =~ "… +4 more"
    assert length(String.split(tip, "\n")) == 10
  end

  test "idle workers are counted as idle, not running" do
    subs = [
      %{
        "id" => "swarm:r",
        "kind" => "agent",
        "name" => "r",
        "status" => "running",
        "live" => true
      },
      %{
        "id" => "swarm:i1",
        "kind" => "agent",
        "name" => "i1",
        "status" => "idle",
        "live" => true
      },
      %{"id" => "swarm:i2", "kind" => "agent", "name" => "i2", "status" => "idle", "live" => true}
    ]

    b = PoliankaWeb.Read.Jobs.badge([], subs)
    assert b.head == "1 sub-agent running, 2 sub-agents idle"
    assert b.n == 1
    assert PoliankaWeb.Read.Jobs.badge([], tl(subs)) == nil
    assert PoliankaWeb.Read.Jobs.live_counts(subs).total == 1
  end

  test "calm list: idle workers fold into their own group, out of the running count" do
    subs = [
      %{"id" => "swarm:r", "node" => "n1", "kind" => "agent", "name" => "busy", "status" => "running"},
      %{"id" => "swarm:i", "node" => "n1", "kind" => "agent", "name" => "ready", "status" => "idle"},
      %{"id" => "bg:t", "node" => "n1", "kind" => "task", "name" => "pytest", "status" => "running"}
    ]

    j = Jobs.session_jobs("n1", @sessions, true, [], subs, @now)
    c = Jobs.calm(j, @now)
    assert Enum.map(c.running, & &1["name"]) |> Enum.sort() == ["busy", "pytest"]
    assert Enum.map(c.idle, & &1["name"]) == ["ready"]
    assigns = %{j: j, now: @now}
    html = rendered_to_string(~H"<PoliankaWeb.Components.Jobs.pop jobs={@j} now={@now} />")
    assert html =~ "2 running"
    assert html =~ ~r/<details class="jp-fold jp-idle"[^>]*>\s*<summary>1 idle worker/
  end

  test "calm list: running rows, finished folded, links to the sheet" do
    j = Jobs.session_jobs("n1", @sessions, true, watches(), subs(), @now)
    assigns = %{j: j, now: @now}
    html = rendered_to_string(~H"<JC.pop jobs={@j} now={@now} />")
    assert html =~ "3 running"
    assert html =~ "lead"
    assert html =~ "train"
    assert html =~ "worker-1"
    assert html =~ "pytest"
    assert html =~ "2m 05s" or html =~ "2m"
    assert html =~ "fix the bug"
    assert html =~ "42%"
    assert html =~ ~s(href="/n/n1?job=swarm%3Aabc")
    assert html =~ ~s(data-job-link="n1")
    assert html =~ "finished today"
    assert html =~ "Tap a job for its live output."
    refute html =~ ">del<"
    m = rendered_to_string(~H|<JC.marker badge={@j.badge} nid="n1" name="lead" />|)
    assert m =~ "data-jobs-pop=\"n1\""
    assert m =~ "⧗"
    c = rendered_to_string(~H|<JC.chip badge={@j.badge} nid="n1" />|)
    assert c =~ ~s(<span class="jn">3</span>)
    assert rendered_to_string(~H|<JC.marker badge={nil} nid="n1" />|) =~ ~r/^\s*$/
  end

  test "calm hides removed and duplicate watches, marks quiet jobs" do
    ws = [
      %{
        "id" => "a",
        "owner" => "n1",
        "name" => "train",
        "state" => "armed",
        "last_kind" => "stalled",
        "last_check_at" => iso(@now - 60),
        "created_at" => iso(@now - 4000)
      },
      %{
        "id" => "b",
        "owner" => "n1",
        "name" => "train",
        "state" => "done",
        "ended_at" => iso(@now - 100)
      },
      %{
        "id" => "c",
        "owner" => "n1",
        "name" => "gone",
        "state" => "removed",
        "ended_at" => iso(@now - 100)
      }
    ]

    ss = [
      %{
        "id" => "swarm:q",
        "node" => "n1",
        "kind" => "agent",
        "name" => "slow",
        "status" => "running",
        "started_at" => iso(@now - 3600),
        "last_activity_at" => iso(@now - 900)
      }
    ]

    j = Jobs.session_jobs("n1", @sessions, true, ws, ss, @now)
    c = Jobs.calm(j, @now)
    names = Enum.map(c.running, & &1["name"]) |> Enum.sort()
    assert names == ["slow", "train"]
    assert Enum.all?(c.running, & &1["quiet"])
    refute Enum.any?(c.finished, &(&1["name"] in ["gone", "train"]))
    assert Jobs.find_job(j, "watch:a", @now)["kind"] == "watch"
    assert Jobs.find_job(j, "swarm:q", @now)["kind"] == "worker"
  end

  test "fmt_when formats epoch ms, s and iso" do
    assert Jobs.fmt_when((@now + 240) * 1000, @now) == "in 4m"
    assert Jobs.fmt_when(@now - 180, @now) == "3m ago"
    assert Jobs.fmt_when(iso(@now), @now) == "now"
    assert Jobs.fmt_eta(14 * 3600, @now) =~ "14h"
  end

  test "job_tail reads a local log_path tail" do
    p = Path.join(System.tmp_dir!(), "jobs_tail_#{System.unique_integer([:positive])}.log")
    File.write!(p, Enum.map_join(1..100, "\n", &"line #{&1}") <> "\n")
    on_exit(fn -> File.rm(p) end)

    assert {:ok, %{lines: ls, source: "file"}} =
             PoliankaWeb.Actions.job_tail(
               "n1",
               %{"jid" => "watch:w", "kind" => "watch", "log_path" => p},
               3,
               scope_of: fn _ -> %{sandbox: nil, roots: [Path.dirname(p)]} end
             )

    assert ls == ["line 98", "line 99", "line 100"]
  end

  test "job_tail refuses a log_path outside the session's roots" do
    d = Path.join(System.tmp_dir!(), "jobs_tail_out_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(d, "root"))
    p = Path.join(d, "secret.log")
    File.write!(p, "secret\n")
    on_exit(fn -> File.rm_rf(d) end)
    job = %{"jid" => "watch:w", "kind" => "watch", "log_path" => p}

    for scope <- [fn _ -> nil end, fn _ -> %{sandbox: nil, roots: [Path.join(d, "root")]} end] do
      r = PoliankaWeb.Actions.job_tail("n1", job, 3, scope_of: scope)
      refute match?({:ok, %{source: "file"}}, r)
    end
  end

  test "swarm workers show their swarm name and lane" do
    alias PoliankaWeb.Read.Jobs
    id = "swarm:session_rose_1795326395282_e73d60443510c88d"
    assert Jobs.job_name(%{"name" => "sandbox-wire"}, id) == "rose · sandbox-wire"
    assert Jobs.job_name(%{"name" => "session_rose_1795326395282_e73d60443510c88d"}, id) == "rose"
    assert Jobs.job_name(%{"name" => "build"}, "bg:abc") == "build"
    assert Jobs.job_name(%{}, "bg:abc") == "bg:abc"
  end

  # a land (hub_worktree land) queued or running in a session: a subagents row of kind "land"
  defp land_row(attrs \\ %{}),
    do:
      Map.merge(
        %{
          "id" => "land:l_1",
          "node" => "n1",
          "kind" => "land",
          "name" => "land wt-x",
          "status" => "running",
          "last_line" => "lint",
          "started_at" => iso(@now - 42)
        },
        attrs
      )

  test "a running land is a job: badge, live count and calm row show its stage and elapsed time" do
    lands = [land_row()]
    b = Jobs.badges(@sessions, true, [], lands, @now)["n1"]
    assert b.n == 1
    assert b.head == "1 land running"
    assert b.tip =~ "⧗ land wt-x — lint"

    rows = Enum.map(lands, &Jobs.sub(&1, true, @now))
    assert Jobs.live_counts(rows) == %{agents: 0, waiting: 0, tasks: 1, lands: 1, total: 1}

    calm = Jobs.calm(%{watches: [], subs: rows}, @now)
    assert [j] = calm.running
    assert j["kind"] == "land"
    assert j["jid"] == "land:l_1"
    assert j["name"] == "land wt-x"
    assert j["last_line"] == "lint"
    assert j["elapsed_s"] == 42
  end

  test "a land row leaves the badge and the count once it is deleted (land finished)" do
    done = [land_row(%{"deleted" => 1})]
    assert Jobs.badges(@sessions, true, [], done, @now) == %{}
    assert Jobs.live_counts(Enum.map(done, &Jobs.sub(&1, true, @now))).total == 0
  end

  test "a land row stops counting when its session is offline" do
    assert Jobs.badges(@sessions, false, [], [land_row()], @now) == %{}
  end
end
