defmodule PoliankaWeb.FoldedTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Flags}
  alias Polianka.Topic.Tables
  alias PoliankaWeb.{Fixtures, Folded, InboxLive}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_folded")
    if Process.whereis(Tables) == nil, do: start_supervised!({Tables, nil})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"folded_store_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)
    {:ok, store: name}
  end

  defp socket(tids), do: %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, tids: tids}}

  defp live_topic(store, on?) do
    tid = "t_fold_#{System.unique_integer([:positive])}"
    Tables.ensure(tid)
    Tables.rebuild(tid, [], 1)

    if on? do
      :ok = Flags.set(:read_tables, tid, true, store)
      :ok = Flags.set(:ets_reads, tid, true, store)
    end

    tid
  end

  test "touches?/2", _ do
    assert Folded.touches?(:all, ["x"])
    assert Folded.touches?(["asks"], ["asks", "x"])
    refute Folded.touches?(["posts"], ["asks"])
  end

  test "touches_keys?/4 narrows by key and scope", _ do
    assert Folded.touches_keys?(:all, :many, ["a"])
    assert Folded.touches_keys?(["a"], :many, ["a"])
    assert Folded.touches_keys?(["a"], [{"a", "k1"}], ["a"])
    refute Folded.touches_keys?(["b"], [{"b", "k1"}], ["a"])
    refute Folded.touches_keys?(["a"], [{"a", "k1"}], ["a"], %{"a" => "k2"})
    assert Folded.touches_keys?(["a"], [{"a", {"k2", 1}}], ["a"], %{"a" => "k2"})
  end

  test "live? needs both flags and ready tables", %{store: store} do
    refute Folded.live?(live_topic(store, false))
    assert Folded.live?(live_topic(store, true))
    refute Folded.live?(nil)
  end

  test "inbox flag on: events are ignored and an unrelated fold does not reload", %{store: store} do
    s = socket([live_topic(store, true)])
    assert {:noreply, ^s} = InboxLive.handle_info({:events, []}, s)
    assert {:noreply, ^s} = InboxLive.handle_info({:folded, 5, ["posts"], [{"posts", "p1"}]}, s)
  end

  test "inbox flag off: folded messages are ignored (events drive the page)", %{store: store} do
    s = socket([live_topic(store, false)])
    assert {:noreply, ^s} = InboxLive.handle_info({:folded, 5, :all, :many}, s)
  end
end
