defmodule Polianka.Topic.FollowTest do
  use ExUnit.Case, async: false
  @moduletag capture_log: true

  alias Polianka.{EventStore, Topic}

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_follow_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :follow_topic_store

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
      "id" => "f#{t}-#{i}",
      "node" => "n1",
      "type" => "post.created",
      "class" => "behavior",
      "origin" => "hub",
      "ts" => "2026-11-22T00:00:00Z",
      "payload" => %{"id" => "p#{i}", "node" => "n1", "takeaway" => "post #{i}", "text" => "x"}
    }

  test "a running topic folds and broadcasts events another writer committed, once, in store order", %{store: store} do
    t = "t_follow_#{System.unique_integer([:positive])}"
    {:ok, pid} = Topic.ensure_started(t)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, _} = EventStore.append(store, t, [ev(t, 1), ev(t, 2)])
    {:ok, evs} = EventStore.Reader.read(store, t, 0, 100)
    # the announcement may name only the last event: the server reads everything it has not folded
    send(pid, {:appended, t, [List.last(evs)]})
    assert_receive {:events, got}, 2000
    assert Enum.map(got, & &1["id"]) == ["f#{t}-1", "f#{t}-2"]

    # a repeated announcement is a no-op
    send(pid, {:appended, t, evs})
    refute_receive {:events, _}, 200
    {:ok, posts} = Topic.rows(t, "posts")
    assert length(posts) == 2

    # announcements for other topics are ignored
    send(pid, {:appended, "other", [%{"seq" => 10_000}]})
    refute_receive {:events, _}, 100
  end
end
