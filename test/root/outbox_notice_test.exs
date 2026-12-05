defmodule Polianka.Root.Server.OutboxNoticeTest do
  use ExUnit.Case, async: true
  alias Polianka.Persist.Latest
  alias Polianka.Root.{MgrQueue, Obligations, Text}
  alias Polianka.Root.Server.{Base, Outbox, State, Sweeps}

  test "a not-delivered reason drops the quoted message, so retries cannot nest the previous notice" do
    inner = "[polianka] manager message not delivered ({:error, \"dead after 1 attempts\"}); kept\nhello"

    err =
      {:error,
       "dead after 1 attempts: native_crash: exited in: :gen_statem.call({:via, Registry, {Polianka.Registry, {:session, \"s_1\"}}}, {:send_message, #{inspect(inner)}}, 15000)\n    ** (EXIT) no process"}

    r = Outbox.undelivered_reason(err)
    refute r =~ "send_message"
    refute r =~ "[polianka]"
    assert r =~ "dead after 1 attempts"
    assert String.length(r) <= 160

    # feeding a notice built from the reason back in does not grow it
    again =
      Outbox.undelivered_reason(
        {:error, "dead: #{r} {:send_message, \"[polianka] manager message not delivered (#{r})\"}"}
      )

    assert String.length(again) <= 160
  end

  @tag :capture_log
  test "a newer notice on the same subject replaces the older one" do
    st = %State{o: %{}, topic: "t"}
    st = Base.notice_line(st, "manager message not delivered (x); kept", "undelivered")
    st = Base.notice_line(st, "manager message not delivered (x); dropped", "undelivered")

    assert {%{notices: []}, text} = Outbox.with_notices(st, "body")
    assert text == "[polianka] manager message not delivered (x); dropped\nbody"
  end

  test "two Overdue items with the same key flush as one item" do
    q =
      MgrQueue.new()
      |> MgrQueue.add(overdue_item("Overdue, waiting on you:\n- first"))
      |> MgrQueue.add(overdue_item("Overdue, waiting on you:\n- second"))

    test_pid = self()
    assert {true, _} = MgrQueue.flush(q, now: 0, force: true, send: &send(test_pid, {:batch, &1}))
    assert_received {:batch, %{"items" => [%{"line" => "Overdue, waiting on you:\n- second"}]}}
  end

  test "a pending Overdue item is dropped once nothing owed by the manager is overdue" do
    st = Sweeps.overdue(state(10_000_000_000))

    assert st.q.pending == []
    assert_received {:put, _}
  end

  test "a pending Overdue item stays while an obligation owed by the manager is still overdue" do
    now = 10_000_000_000
    since = Text.iso(now - 7_200_000)
    obl = %{"msgs" => [%{"from" => "r", "at" => since, "text" => "hi"}], "nudged" => %{}}
    v = %{root_sid: "r", asks: [], actions_queued: [], children: [], store: obl}
    [row] = Enum.filter(Obligations.list(v, now), &(&1["kind"] == "message"))

    # already nudged, so take_overdue has nothing new to report, but the row is still overdue
    obl = put_in(obl, ["nudged"], %{row["id"] => Text.iso(now)})
    st = Sweeps.overdue(state(now, obl))

    assert [%{"key" => "overdue"}] = st.q.pending
  end

  defp overdue_item(line),
    do: %{"key" => "overdue", "kind" => "ledger", "needs" => true, "at" => "2026-01-01T00:00:00Z", "line" => line}

  defp state(now, obl \\ Obligations.new()) do
    q = MgrQueue.add(MgrQueue.new(), overdue_item("Overdue, waiting on you:\n- one"))

    %State{
      o: %{now: fn -> now end},
      topic: "t",
      root_sid: "r",
      q: q,
      obl: obl,
      watch: %{attempts: 0},
      wr: %Latest{pid: self(), file: "unused.json"}
    }
  end
end
