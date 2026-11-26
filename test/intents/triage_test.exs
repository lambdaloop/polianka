defmodule Polianka.Intents.TriageTest do
  # G40 (in-doubt intent triage) and B85 (recovery never asks Lili; finished sessions get no Retry)
  use ExUnit.Case, async: true
  alias Polianka.Intents.Triage

  @now DateTime.to_unix(~U[2026-11-22 12:00:00Z], :millisecond)
  defp rec(id, action, cmd, node \\ "s1", at \\ "2026-11-22T11:00:00Z"),
    do: %{
      "id" => id,
      "node" => node,
      "action" => action,
      "details" => %{"cmd" => cmd},
      "began_at" => at,
      "outcome" => nil
    }

  test "harmless: setup and reads repeat safely; anything risky does not" do
    assert Triage.harmless?(rec("i", "custom", "cd x && pixi install && ls"))
    assert Triage.harmless?(rec("i", "download", "curl -O https://x/y"))
    refute Triage.harmless?(rec("i", "custom", "pixi install && rm -rf out"))
    refute Triage.harmless?(rec("i", "download", "curl -O https://x/y && rsync a b:"))
    refute Triage.harmless?(rec("i", "compute_submit", "sbatch run.sh"))
    assert Triage.harmless?(%{"action" => "upload", "details" => %{"idempotent" => true}})
  end

  test "triage: owner, manager, stale, never Lili" do
    live = %{"name" => "w1", "state" => "live"}
    assert {:owner, "w1 began it"} = Triage.triage(rec("i", "compute_submit", "sbatch a"), live, @now)

    assert {:manager, "its session is gone"} =
             Triage.triage(rec("i", "compute_submit", "sbatch a"), %{"state" => "done"}, @now)

    assert {:manager, _} = Triage.triage(rec("i", "compute_submit", "sbatch a"), nil, @now)

    assert {:auto, "stale (13 h old)"} =
             Triage.triage(rec("i", "upload", "scp a b:", "s1", "2026-11-21T23:00:00Z"), live, @now)
  end

  test "plan closes every open intent by recovery and routes the wakes" do
    owners = %{"s1" => %{"name" => "w1", "state" => "live"}, "s2" => %{"name" => "w2", "state" => "done"}}

    intents = [
      rec("i1", "compute_submit", "sbatch a", "s1"),
      rec("i2", "upload", "scp f h:/x", "s2"),
      rec("i3", "custom", "pixi install", "s1"),
      Map.put(rec("i4", "custom", "rm x", "s1"), "outcome", "ok")
    ]

    p = Triage.plan(intents, &owners[&1], @now)

    assert Enum.map(p.events, fn {"intent.completed", _, pl} -> {pl["intent"], pl["by"], pl["verdict"]} end) ==
             [{"i1", "recovery", "unknown"}, {"i2", "recovery", "unknown"}, {"i3", "recovery", "unknown"}]

    assert %{"s1" => w} = p.wakes
    assert w =~ "intent_end({id: \"i1\""
    refute w =~ "i3"
    assert [m] = p.for_manager
    assert m =~ "(it was w2's)" and m =~ "i2"
    assert [c] = p.closed
    assert c =~ "harmless"
    refute Enum.any?([w, m | p.closed], &(&1 =~ ~r/\bLili,|ask Lili now/))
  end

  test "B85: finished sessions are left alone after a crash, interrupted ones continue" do
    assert Triage.session_action(%{"status" => "complete"}) == :none
    assert Triage.session_action(%{"status" => "paused", "status_reason" => "user"}) == :none

    assert Triage.session_action(%{"status" => "paused", "status_reason" => "root_crash", "was" => "working"}) ==
             :continue

    assert Triage.session_action(%{"status" => "paused", "status_reason" => "root_crash", "outstanding" => true}) ==
             :idle

    assert Triage.session_action(%{"status" => "paused", "status_reason" => "root_crash"}) == :leave_idle
    refute Triage.retry_card?(%{"status" => "complete", "start_failed" => true})
    refute Triage.retry_card?(%{"status" => "idle", "status_reason" => "root_crash", "start_failed" => true})

    assert Triage.retry_card?(%{
             "status" => "paused",
             "status_reason" => "root_crash",
             "was" => "working",
             "start_failed" => true
           })
  end

  describe "session_action with outstanding facts" do
    test "in-process work resumes, a watch keeps it idle, Lili-stopped is left idle" do
      base = %{"status" => "paused", "status_reason" => "root_exit"}
      assert Polianka.Intents.Triage.session_action(Map.put(base, "facts", %{"jobs" => ["j1"]})) == :continue
      assert Polianka.Intents.Triage.session_action(Map.put(base, "facts", %{"watches" => ["ci"]})) == :idle

      assert Polianka.Intents.Triage.session_action(
               Map.put(base, "facts", %{"watches" => [%{"name" => "g", "hard" => true}]})
             ) == :leave_idle

      assert Polianka.Intents.Triage.session_action(Map.put(base, "facts", %{"jobs" => ["j"], "stoppedByLili" => true})) ==
               :leave_idle

      assert Polianka.Intents.Triage.session_action(Map.put(base, "facts", %{})) == :leave_idle
    end
  end
end
