defmodule PoliankaWeb.JobsRunRowTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.Read.Jobs

  @now 1_800_000_000
  defp iso(t), do: t |> DateTime.from_unix!() |> DateTime.to_iso8601()

  @sessions [%{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running"}]

  # a command requested through hub_run_approved: a subagents row of kind "run"
  defp run_row(attrs \\ %{}),
    do:
      Map.merge(
        %{
          "id" => "run:br_1",
          "node" => "n1",
          "kind" => "run",
          "name" => "git status",
          "status" => "running",
          "last_line" => "waiting for approval",
          "started_at" => iso(@now - 42)
        },
        attrs
      )

  test "a command waiting for approval is a live job: badge, live count and calm row" do
    runs = [run_row()]
    b = Jobs.badges(@sessions, true, [], runs, @now)["n1"]
    assert b.n == 1
    assert b.head == "1 command running"
    assert b.tip =~ "git status — waiting for approval"

    rows = Enum.map(runs, &Jobs.sub(&1, true, @now))
    assert Jobs.live_counts(rows) == %{agents: 0, waiting: 0, tasks: 1, lands: 0, total: 1}

    calm = Jobs.calm(%{watches: [], subs: rows}, @now)
    assert [j] = calm.running
    assert j["kind"] == "run"
    assert j["jid"] == "run:br_1"
    assert j["last_line"] == "waiting for approval"
    assert j["elapsed_s"] == 42
  end

  test "a command still waiting for approval after a day stays live (not lost)" do
    rows = [Jobs.sub(run_row(%{"started_at" => iso(@now - 2 * 86_400)}), true, @now)]
    assert Jobs.live_counts(rows).total == 1
  end

  test "a finished command leaves the badge and the count" do
    done = [run_row(%{"status" => "done", "last_line" => "done exit 0", "ended_at" => iso(@now - 1)})]
    assert Jobs.badges(@sessions, true, [], done, @now) == %{}
    assert Jobs.live_counts(Enum.map(done, &Jobs.sub(&1, true, @now))).total == 0
  end

  test "a session keeps its 10 newest finished commands and every live one" do
    finished =
      for i <- 1..12 do
        run_row(%{
          "id" => "run:br_#{i}",
          "name" => "cmd #{i}",
          "status" => "done",
          "last_line" => "done exit 0",
          "started_at" => iso(@now - 200 + i),
          "ended_at" => iso(@now - 200 + i)
        })
      end

    live = run_row(%{"id" => "run:br_live", "name" => "mix test", "started_at" => iso(@now - 5)})

    ids =
      Jobs.session_jobs("n1", @sessions, true, [], [live | finished], @now).subs
      |> Enum.filter(&(&1["kind"] == "run"))
      |> Enum.map(& &1["id"])

    assert length(ids) == 11
    assert "run:br_live" in ids
    assert "run:br_12" in ids
    refute "run:br_1" in ids
    refute "run:br_2" in ids
  end
end
