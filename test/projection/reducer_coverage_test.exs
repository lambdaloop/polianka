defmodule Polianka.ReducerCoverageTest do
  @moduledoc """
  Reducers and upcasters that were only exercised by the retired TS parity fixtures:
  replay_gap, turn.started, ui.dialog_opened/closed, proposal.resolved, drift.flagged/cleared,
  and every v1 clause of `Protocol.Upcast`.
  """
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Protocol.Upcast

  defp ev(type, payload, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "e_" <> Integer.to_string(System.unique_integer([:positive])),
        "topic" => "t_1",
        "seq" => nil,
        "node" => "s_1",
        "gen" => 1,
        "ts" => "2026-11-10T00:00:00.000Z",
        "received_at" => "2026-11-10T00:00:00.000Z",
        "type" => type,
        "class" => nil,
        "takeaway" => nil,
        "origin" => "ext",
        "v" => 2,
        "payload" => payload
      },
      extra
    )
  end

  defp base(settings \\ %{}) do
    Projection.new()
    |> Projection.apply(
      ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => "t", "settings" => settings}, "gen" => 1})
    )
    |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))
  end

  defp row(st, table, id_key, id), do: Enum.find(Projection.rows(st, table), &(&1[id_key] == id))

  test "replay_gap appends the gap to the topic's ingest row" do
    st = base() |> Projection.apply(ev("replay_gap", %{"from" => 3, "to" => 7, "reason" => "restart"}))
    [r] = Enum.filter(Projection.rows(st, "topic_ingest"), &(&1["topic"] == "t_1"))
    assert [[3, 7, "2026-11-10T00:00:00.000Z", "ext", "restart"]] = r["gaps"]
  end

  test "turn.started is remembered and a quiet turn.ended records its span" do
    st =
      base()
      |> Projection.apply(ev("turn.started", %{}, %{"ts" => "2026-11-10T00:00:00.000Z"}))
      |> Projection.apply(ev("turn.ended", %{"quiet" => true}, %{"ts" => "2026-11-10T00:00:30.000Z"}))

    [q] = Projection.rows(st, "quiet_turns")
    assert q["node"] == "s_1"
    assert q["started_at"] =~ "2026-11-10T00:00:00"
  end

  test "ui.dialog_opened opens a dialog and an inbox item, ui.dialog_closed resolves both" do
    st =
      base()
      |> Projection.apply(
        ev("ui.dialog_opened", %{
          "dialog_id" => "d1",
          "method" => "confirm",
          "title" => "Sure?",
          "remote_answerable" => true
        })
      )

    assert %{"status" => "open", "method" => "confirm"} = row(st, "ui_dialogs", "dialog_id", "d1")
    assert Enum.any?(Projection.rows(st, "inbox_items"), &(&1["source_type"] == "dialog" and &1["source_id"] == "d1"))

    st = Projection.apply(st, ev("ui.dialog_closed", %{"dialog_id" => "d1", "outcome" => "timed_out", "via" => "web"}))
    assert %{"status" => "timed_out", "closed_via" => "web"} = row(st, "ui_dialogs", "dialog_id", "d1")
    refute Enum.any?(Projection.rows(st, "inbox_items"), &(&1["source_id"] == "d1" and &1["state"] == "open"))

    # a close for an unknown dialog changes nothing
    assert Projection.apply(st, ev("ui.dialog_closed", %{"dialog_id" => "nope"})).tables == st.tables
  end

  test "proposal.resolved resolves an open proposal, and a deferral keeps it open" do
    created = fn pid -> ev("proposal.created", %{"proposal" => pid, "kind" => "other", "body" => %{}}) end
    st = base() |> Projection.apply(created.("p1")) |> Projection.apply(created.("p2"))
    st = Projection.apply(st, ev("proposal.resolved", %{"proposal" => "p1", "outcome" => "adopted", "note" => "ok"}))
    st = Projection.apply(st, ev("proposal.resolved", %{"proposal" => "p2", "outcome" => "deferred"}))
    assert %{"state" => "resolved", "outcome" => "adopted", "note" => "ok"} = row(st, "proposals", "id", "p1")
    assert %{"state" => "open", "outcome" => "deferred"} = row(st, "proposals", "id", "p2")
  end

  test "drift.flagged opens a flag only for topics with drift_flags on, drift.cleared closes it" do
    flag =
      ev("drift.flagged", %{
        "flag_id" => "f1",
        "severity" => "high",
        "by" => "rule",
        "heuristics" => ["repeat_calls"],
        "reason" => "loop"
      })

    off = Projection.apply(base(), flag)
    assert Projection.rows(off, "drift_flags") == []

    st = Projection.apply(base(%{"drift_flags" => true}), flag)
    assert %{"state" => "open", "severity" => "high"} = row(st, "drift_flags", "id", "f1")
    assert Enum.any?(Projection.rows(st, "inbox_items"), &(&1["source_type"] == "drift" and &1["source_id"] == "f1"))
    # the same flag id again is ignored
    assert Projection.apply(st, flag).tables == st.tables

    st = Projection.apply(st, ev("drift.cleared", %{"flag_id" => "f1", "reason" => "recovered"}))
    assert %{"state" => "cleared", "cleared_reason" => "recovered"} = row(st, "drift_flags", "id", "f1")
  end

  describe "v1 upcasts" do
    test "turn.ended tools_used map becomes a sorted list" do
      assert %{"tools_used" => ["a", "b"]} = Upcast.upcast("turn.ended", %{"tools_used" => %{"b" => 1, "a" => 2}}, 1)
    end

    test "session.paused/resumed: bad actor becomes auto, bad via is dropped" do
      for t <- ["session.paused", "session.resumed"] do
        assert %{"actor" => "auto"} = out = Upcast.upcast(t, %{"actor" => nil, "via" => "recovery"}, 1)
        refute Map.has_key?(out, "via")
        assert %{"actor" => "human", "via" => "web"} = Upcast.upcast(t, %{"actor" => "human", "via" => "web"}, 1)
      end
    end

    test "ledger.appended: unknown link kinds become file and keep the original" do
      p = %{"entry" => %{"links" => [%{"kind" => "ref", "path" => "x"}, %{"kind" => "result"}]}}

      assert %{"entry" => %{"links" => [%{"kind" => "file", "orig_kind" => "ref"}, %{"kind" => "result"}]}} =
               Upcast.upcast("ledger.appended", p, 1)
    end

    test "result.created: unknown attachment kinds become file" do
      p = %{"post" => %{"attachments" => [%{"kind" => "text"}, %{"kind" => "image"}]}}

      assert %{"post" => %{"attachments" => [%{"kind" => "file", "orig_kind" => "text"}, %{"kind" => "image"}]}} =
               Upcast.upcast("result.created", p, 1)
    end

    test "ui.dialog_opened: a custom method renders as input" do
      assert %{"method" => "input", "orig_method" => "custom"} =
               Upcast.upcast("ui.dialog_opened", %{"method" => "custom"}, 1)

      assert %{"method" => "select"} = Upcast.upcast("ui.dialog_opened", %{"method" => "select"}, 1)
    end

    test "guard.decision: a null tool becomes an empty string" do
      assert %{"tool" => ""} = Upcast.upcast("guard.decision", %{"tool" => nil}, 1)
      assert %{"tool" => "bash"} = Upcast.upcast("guard.decision", %{"tool" => "bash"}, 1)
    end

    test "other types, and nil/0 versions, go through the same chain" do
      assert Upcast.upcast("session.status", %{"a" => 1}, 1) == %{"a" => 1}
      assert Upcast.upcast("guard.decision", %{"tool" => nil}, nil) == %{"tool" => ""}
      assert Upcast.upcast("guard.decision", %{"tool" => nil}, 0) == %{"tool" => ""}
      assert Upcast.upcast("guard.decision", %{"tool" => nil}, Upcast.current_version()) == %{"tool" => nil}
    end
  end
end
