defmodule Polianka.Edge.PickMarkTest do
  # A pick jcode parks for its next request is marked on the edge row and published to the core row as pick_queued;
  # jcode's level report runs the pick, so the mark is dropped on the edge row and published cleared.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.{EffortResend, Mirror}
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore

  setup do
    dir = Path.join(System.tmp_dir!(), "pick_mark_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db = EdgeStore.open(Path.join(dir, "runtime.db"))
    on_exit(fn -> File.rm_rf(dir) end)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"pick_mark_tab_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)

    :ok =
      SessionTable.put(pid, %{
        "id" => "s1",
        "topic" => "t1",
        "status" => "live",
        "model" => "anthropic/claude-haiku-5-5",
        "thinking" => "xhigh",
        "effort_armed_at" => nil
      })

    me = self()
    publish = fn sid, topic, ev -> send(me, {:event, sid, topic, ev}) end
    {:ok, st: %{stab: tab, stab_pid: pid, topic: "t1", o: %{publish: publish}, roots: %{}}}
  end

  test "a parked pick is marked on the edge row and published to the core row", %{st: st} do
    st = EffortResend.queued(st, "s1")

    assert Mirror.row(st, "s1")["pick_queued"] == true
    assert_received {:event, "s1", "t1", %{"type" => "session.status", "payload" => %{"pick_queued" => true}}}
  end

  test "jcode's level report drops the mark on the edge row and publishes it cleared", %{st: st} do
    st = EffortResend.queued(st, "s1")
    assert_received {:event, "s1", "t1", _}

    st = EffortResend.seen(st, "s1", :report, "xhigh")

    assert Mirror.row(st, "s1")["pick_queued"] == nil
    assert_received {:event, "s1", "t1", %{"type" => "session.status", "payload" => %{"pick_queued" => nil}}}
  end
end
