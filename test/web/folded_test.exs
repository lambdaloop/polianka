defmodule PoliankaWeb.FoldedTest do
  use ExUnit.Case, async: false
  alias Polianka.EventStore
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

    {:ok, _} =
      start_supervised(
        {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )

    {:ok, store: name}
  end

  defp socket(tids), do: %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, tids: tids}}

  # `ready?: false` is a topic whose Topic.Server has not restored (its tables are not ready)
  defp live_topic(ready?) do
    tid = "t_fold_#{System.unique_integer([:positive])}"
    Tables.ensure(tid)
    if ready?, do: Tables.rebuild(tid, [], 1)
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

  test "live? needs ready tables" do
    refute Folded.live?(live_topic(false))
    assert Folded.live?(live_topic(true))
    refute Folded.live?(nil)
  end

  test "inbox with ready tables: events are ignored and an unrelated fold does not reload" do
    s = socket([live_topic(true)])
    assert {:noreply, ^s} = InboxLive.handle_info({:events, []}, s)
    assert {:noreply, ^s} = InboxLive.handle_info({:folded, 5, ["posts"], [{"posts", "p1"}]}, s)
  end

  test "inbox without ready tables: folded messages are ignored (events drive the page)" do
    s = socket([live_topic(false)])
    assert {:noreply, ^s} = InboxLive.handle_info({:folded, 5, :all, :many}, s)
  end
end
