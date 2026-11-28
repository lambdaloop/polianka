defmodule Polianka.Tools.Hub.HubListFiltersTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Tools.Hub

  @topic "tp_list_filters"
  @at "2024-11-20T00:00:00Z"
  @old "2024-11-01T00:00:00Z"

  defp ev(id, type, payload, node \\ nil, at \\ @at),
    do: %{
      "id" => id,
      "seq" => 0,
      "rowid" => 0,
      "type" => type,
      "topic" => @topic,
      "node" => node,
      "ts" => at,
      "received_at" => at,
      "payload" => payload
    }

  defp spawned(id, name, status, thread, at \\ @at, detail \\ nil) do
    ev(
      id <> "_spawn",
      "session.spawned",
      %{
        "session" => %{
          "id" => id,
          "name" => name,
          "parent" => "s_root",
          "topic" => @topic,
          "status" => status,
          "status_detail" => detail
        },
        "spawn" => %{"thread" => thread}
      },
      id,
      at
    )
  end

  defp proj do
    [
      ev("h", "topic.hello", %{
        "topic" => %{"id" => @topic, "name" => "list", "root_session" => "s_root", "host" => "h", "settings" => %{}}
      }),
      spawned("w1", "Alpha agent", "working", "T1"),
      spawned("i1", "Beta idle", "idle", "T2"),
      spawned("g1", "Gamma stopped", "stopped", "T1"),
      spawned("d1", "Delta done", "idle", "T2"),
      ev("d1_done", "session.completed", %{"node" => "d1"}, "d1"),
      spawned("e1", "Epsilon ask", "waiting_ask", "T2"),
      spawned("z1", "Zeta waits manager", "idle", nil),
      ev(
        "z1_wait",
        "session.status",
        %{"node" => "z1", "status" => "idle", "waiting_on" => [%{"session" => "s_root"}]},
        "z1"
      ),
      spawned("y1", "Eta waiter", "working", nil),
      ev(
        "y1_wait",
        "session.status",
        %{"node" => "y1", "status" => "working", "waiting_on" => [%{"session" => "w1"}]},
        "y1"
      ),
      spawned("o1", "Old one", "idle", nil, @old),
      spawned("x1", "Err one", "errored", nil, @at, "timeout")
    ]
    |> Enum.reduce(Projection.new(), &Projection.apply(&2, &1))
  end

  defp ctx, do: %{proj: proj(), topic: @topic, session: "s_root"}

  # the fixture's ids (the root session is left out), sorted, and the text the call returns
  defp list(args) do
    {:ok, _evs, %{"text" => text, "details" => %{"sessions" => rows}}} = Hub.build("hub_list", args, ctx())
    {text, rows |> Enum.map(& &1["id"]) |> Enum.reject(&(&1 == "s_root")) |> Enum.sort()}
  end

  defp ids(args), do: args |> list() |> elem(1)

  test "the default call lists open sessions (not complete) as short rows with no status line or jobs" do
    {text, got} = list(%{})
    assert got == ~w(e1 g1 i1 o1 w1 x1 y1 z1)
    refute text =~ "Delta done"
    refute text =~ "jobs:"
    assert text =~ "Alpha agent (w1) working · T1"
    refute text =~ "timeout"
  end

  test "default rows carry exactly id, name, status and thread" do
    {:ok, _evs, %{"details" => %{"sessions" => rows}}} = Hub.build("hub_list", %{}, ctx())
    assert rows != []
    assert Enum.all?(rows, &(Enum.sort(Map.keys(&1)) == ~w(id name status thread)))
    assert Enum.find(rows, &(&1["id"] == "z1"))["thread"] == nil
  end

  test "status filters: complete, working, idle, stopped, and open excludes complete" do
    assert ids(%{"status" => "complete"}) == ~w(d1)
    assert ids(%{"status" => "working"}) == ~w(w1 y1)
    assert ids(%{"status" => "idle"}) == ~w(i1 o1 z1)
    assert ids(%{"status" => "stopped"}) == ~w(g1)
    assert ids(%{"status" => "open"}) == ~w(e1 g1 i1 o1 w1 x1 y1 z1)
  end

  test "since active keeps the live statuses; a time keeps sessions updated at or after it" do
    assert ids(%{"since" => "active"}) == ~w(e1 w1 y1)
    assert ids(%{"since" => "2024-11-10T00:00:00Z"}) == ~w(e1 g1 i1 w1 x1 y1 z1)
    assert ids(%{"since" => "2h"}) == []
  end

  test "since with an unreadable value is an error, not an empty list" do
    assert {:error, "hub_list: since must be active, a duration like 2h, or an ISO 8601 time"} =
             Hub.build("hub_list", %{"since" => "nonsense"}, ctx())
  end

  test "thread matches the label the session was spawned with" do
    assert ids(%{"thread" => "T1"}) == ~w(g1 w1)
    assert ids(%{"thread" => "T2"}) == ~w(e1 i1)
  end

  test "name is a case-insensitive substring of the session name" do
    assert ids(%{"name" => "alpha"}) == ~w(w1)
    assert ids(%{"name" => "ALPHA"}) == ~w(w1)
    assert ids(%{"name" => "waiter"}) == ~w(y1)
    assert ids(%{"name" => "err"}) == ~w(x1)
  end

  test "needs: lili is an open ask, manager a wait on the calling session, session a wait on another session" do
    assert ids(%{"needs" => "lili"}) == ~w(e1)
    assert ids(%{"needs" => "manager"}) == ~w(z1)
    assert ids(%{"needs" => "session"}) == ~w(y1)
  end

  test "an unknown needs value is an error" do
    assert {:error, "hub_list: needs must be lili, manager or session"} =
             Hub.build("hub_list", %{"needs" => "bogus"}, ctx())
  end

  test "filters combine with AND" do
    assert ids(%{"status" => "working", "since" => "active", "thread" => "T1"}) == ~w(w1)
  end

  test "include_status_line adds the status line and jobs, and only then" do
    {text, got} = list(%{"include_status_line" => true})
    assert got == ~w(e1 g1 i1 o1 w1 x1 y1 z1)
    assert text =~ "Err one (x1) errored: timeout"
    assert text =~ "Alpha agent (w1) working · T1"

    {:ok, _evs, %{"details" => %{"sessions" => rows}}} =
      Hub.build("hub_list", %{"include_status_line" => true}, ctx())

    assert Enum.all?(rows, &(Enum.sort(Map.keys(&1)) == ~w(id jobs name status status_detail thread)))
  end
end
