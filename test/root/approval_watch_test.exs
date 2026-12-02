defmodule Polianka.Root.ApprovalWatchTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.ApprovalWatch, as: W

  @now 1_800_000_000_000
  @cfg %{first: 300, every: 900, note: 900}
  @marker "waiting on manager"

  defp iso(ms), do: DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601()

  defp card(id, age_s, o \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "session" => "s1",
        "status" => "open",
        "route" => "manager",
        "irreversible_class" => "delete",
        "takeaway" => "delete build dir",
        "created_at" => iso(@now - age_s * 1000)
      },
      o
    )
  end

  defp plan(asks, seen \\ [], sessions \\ []), do: W.plan(asks, sessions, @now, seen, @cfg)

  test "no reminder before the first interval, one at five minutes" do
    assert plan([card("A", 299)]).lines == []
    assert [%{"key" => "approval:A:1", "line" => line}] = plan([card("A", 300)]).lines
    assert line =~ "hub_approve"
    assert line =~ "never sent to Lili"
  end

  test "a reminder is raised once per slot and again every fifteen minutes" do
    assert plan([card("A", 400)], ["approval:A:1"]).lines == []

    assert [%{"key" => "approval:A:2"}] =
             plan([card("A", 300 + 900), card("B", 10)], ["approval:A:1", "approval:A:session"]).lines

    assert plan([card("A", 300 + 899)], ["approval:A:1", "approval:A:session"]).lines == []

    assert [%{"key" => "approval:A:3"}] =
             plan([card("A", 300 + 1800)], ["approval:A:1", "approval:A:2", "approval:A:session"]).lines
  end

  test "an answered card gets no more reminders" do
    assert plan([card("A", 5000, %{"status" => "answered"})]).lines == []
    assert plan([]).lines == []
  end

  test "access cards routed to the manager are reminded, cards for Lili or without a route are not" do
    access = card("X", 600, %{"route" => nil, "access" => %{"op" => "request", "route" => "manager"}})
    assert [%{"key" => "approval:X:1"}] = plan([access]).lines
    assert plan([card("L", 600, %{"route" => nil}), card("M", 600, %{"route" => "lili"})]).lines == []
  end

  test "a card pending fifteen minutes tells its session and reminds the manager once" do
    p = plan([card("A", 900)])
    assert [{"s1", text}] = p.notes
    assert text =~ "still waiting on the manager"
    assert Enum.sort(Enum.map(p.lines, & &1["key"])) == ["approval:A:1", "approval:A:session"]

    again = plan([card("A", 960)], ["approval:A:1", "approval:A:session"])
    assert again.notes == []
    assert again.lines == []
    assert plan([card("A", 890)]).notes == []
  end

  test "the session shows waiting on manager while its own card is pending and loses it when answered" do
    sessions = [%{"id" => "s1", "status" => "working"}, %{"id" => "s2", "status" => "working"}]
    assert plan([card("A", 10)], [], sessions).status == [{"s1", @marker}]

    marked = [%{"id" => "s1", "status" => "working", "status_detail" => @marker}]
    assert plan([card("A", 10)], [], marked).status == []
    assert plan([], [], marked).status == [{"s1", nil}]
    assert plan([card("A", 10, %{"status" => "answered"})], [], marked).status == [{"s1", nil}]
  end

  defmodule Io do
    @moduledoc false
    def read(table), do: Process.get({:rows, table}, [])
    def emit(type, node, payload), do: send(self(), {:emit, type, node, payload})
  end

  test "run reads the sessions, emits the status marker, sends the note and returns the lines" do
    Process.put({:rows, "sessions"}, [%{"id" => "s1", "status" => "working"}])
    me = self()

    o = %{
      read: {Io, :read, []},
      emit: {Io, :emit, []},
      now: @now,
      cfg: @cfg,
      note: fn sid, text -> send(me, {:note, sid, text}) end
    }

    lines = W.run(o, [], [card("A", 1000)])

    assert Enum.map(lines, & &1["key"]) |> Enum.sort() == ["approval:A:1", "approval:A:session"]
    assert_received {:emit, "session.status", "s1", %{"status_detail" => @marker}}
    assert_received {:note, "s1", text}
    assert text =~ "waiting on the manager"
  end
end
