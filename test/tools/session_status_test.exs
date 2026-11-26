defmodule Polianka.Tools.SessionStatusTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.SessionStatus, as: S

  test "C37 working shows the newest tool and elapsed" do
    rt = %{"active" => true, "tools" => [%{"name" => "read", "at" => 0}, %{"name" => "bash", "at" => 1_000}]}
    assert S.compute(%{"status" => "working"}, rt, 76_000) == {"working", "bash (1m15s)"}

    assert S.compute(%{"status" => "working"}, %{"active" => true, "tools" => [%{"name" => "x", "at" => 0}]}, 5_000) ==
             {"working", "x (5s)"}

    assert S.compute(%{"status" => "working", "completing" => true}, %{"active" => true}, 0) ==
             {"working", "completing after this turn"}
  end

  test "C37 idle variants" do
    assert S.compute(%{"status" => "idle"}, %{"dialogs" => [%{"title" => "Pick"}]}) == {"waiting_ask", "dialog: Pick"}

    assert S.compute(%{"status" => "idle"}, %{"blocking_asks" => [%{"takeaway" => "ok?"}]}) ==
             {"waiting_ask", "waiting for Lili: ok?"}

    assert S.compute(%{"status" => "idle"}, %{"autonomy" => "hold"}) == {"idle", "on hold"}
    assert {"idle", "stopped by Lili" <> _} = S.compute(%{"status" => "idle", "stopped_by" => "lili"}, %{})
    assert S.compute(%{"status" => "paused", "status_reason" => "settled"}, %{}) == {"idle", "finished"}
    assert S.compute(%{"status" => "complete", "outcome" => "shipped"}, %{}) == {"complete", "shipped"}
    assert S.compute(%{"status" => "idle"}, %{"last_takeaway" => "t"}) == {"idle", "done: t"}

    assert S.compute(%{"status" => "idle"}, %{"handoff_detail" => "handoff: preparing"}) ==
             {"idle", "handoff: preparing"}
  end

  test "C38 payload board fields" do
    p =
      S.payload(
        %{"status" => "idle", "report_takeaway" => "r", "context_tokens" => 5, "sandbox" => %{"state" => "on"}},
        %{"waiting_on" => [%{"id" => "o1"}], "autonomy" => "auto"}
      )

    assert p["report_takeaway"] == "r" and p["context_tokens"] == 5 and p["sandbox_state"] == "on"
    assert p["waiting_on"] == [%{"id" => "o1"}] and p["autonomy_effective"] == "auto" and p["cost_usd"] == 0
  end

  test "C39 work snapshot only on change" do
    rt = %{"active" => true, "tools" => [%{"name" => "bash", "at" => 0}], "agents" => ["a"], "jobs" => []}
    w = S.work(%{"status" => "working"}, rt)
    assert w == %{"agents" => ["a"], "jobs" => [], "tool" => "bash"}
    assert S.work(%{"status" => "working", "work" => w}, rt) == nil
    assert S.work(%{"status" => "paused"}, rt) == nil
  end
end
