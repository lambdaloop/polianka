defmodule Polianka.Topic.CatchUpTickTest do
  use ExUnit.Case, async: false
  @moduletag capture_log: true

  alias Polianka.{EventStore, Topic}

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_catch_up_tick_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :catch_up_tick_store

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    {:ok, store: store}
  end

  defp ev(t, i),
    do: %{
      "id" => "c#{t}-#{i}",
      "node" => "n1",
      "type" => "post.created",
      "class" => "behavior",
      "origin" => "hub",
      "ts" => "2026-11-22T00:00:00Z",
      "payload" => %{"id" => "p#{i}", "node" => "n1", "takeaway" => "post #{i}", "text" => "x"}
    }

  test "a tick folds events a foreign writer committed without pubsub and records topic.caught_up", %{store: store} do
    t = "t_tick_#{System.unique_integer([:positive])}"
    {:ok, pid} = Topic.ensure_started(t)

    # a foreign writer commits straight to the store: no pubsub announcement reaches this server
    {:ok, _} = EventStore.append(store, t, [ev(t, 1), ev(t, 2)])
    {:ok, posts} = Topic.rows(t, "posts")
    assert posts == []

    send(pid, :catch_up_tick)
    :sys.get_state(pid)

    {:ok, posts} = Topic.rows(t, "posts")
    assert length(posts) == 2

    {:ok, evs} = EventStore.Reader.read(store, t, 0, 100)
    caught = Enum.filter(evs, &(&1["type"] == "topic.caught_up"))
    assert [%{"payload" => %{"from_seq" => 0, "to_seq" => 2, "lag_ms" => lag}}] = caught
    assert is_integer(lag) and lag >= 0

    # a tick with nothing missed records nothing
    send(pid, :catch_up_tick)
    :sys.get_state(pid)
    {:ok, evs2} = EventStore.Reader.read(store, t, 0, 100)
    assert length(evs2) == length(evs)
  end

  test "a tick is skipped while the server has no store head ahead of its fold", %{store: store} do
    t = "t_tick_idle_#{System.unique_integer([:positive])}"
    {:ok, pid} = Topic.ensure_started(t)

    send(pid, :catch_up_tick)
    :sys.get_state(pid)
    {:ok, evs} = EventStore.Reader.read(store, t, 0, 100)
    assert evs == []
  end
end
