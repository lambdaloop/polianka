defmodule Polianka.Core.ToolHandler.CheckpointTest do
  use ExUnit.Case, async: true
  alias Polianka.Core.ToolHandler
  alias Polianka.EventStore

  @moduletag :tmp_dir
  @key ToolHandler.checkpoint_key()

  setup %{tmp_dir: dir} do
    {:ok, store} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)

    %{store: store}
  end

  defp seed(store, from, to) do
    for i <- from..to do
      topic = "t_ck#{rem(i, 3)}"
      ev = %{"id" => "e_ck#{i}", "type" => "session.spawned", "node" => "s#{i}", "ts" => "2026-11-22T12:00:00Z",
             "payload" => %{"session" => %{"id" => "s#{i}", "name" => "n#{i}", "host" => "ws1"}}}
      {:ok, _} = EventStore.append(store, topic, [ev])
    end
  end

  defp start(store, opts \\ []) do
    {:ok, h} = ToolHandler.start_link(Keyword.merge([name: nil, store: store, page: 7], opts))
    # the replay runs in handle_continue: any call returns after it
    {h, ToolHandler.last_replay(h)}
  end

  defp stop(h), do: GenServer.stop(h)

  test "restore from checkpoint replays only the tail and equals a full rebuild", %{store: store} do
    seed(store, 1, 40)
    {h, r} = start(store)
    assert %{from: :full, events: 40} = r
    # a full rebuild checkpoints right away
    assert {_, _} = EventStore.checkpoint_get(store, @key)
    stop(h)

    seed(store, 41, 52)
    {h, r} = start(store)
    assert %{from: :checkpoint, events: 12} = r
    restored = ToolHandler.projection(h)
    stop(h)

    {h, r} = start(store, checkpoint: false)
    assert %{from: :full, events: 52} = r
    assert ToolHandler.projection(h) == restored
    stop(h)
  end

  test "terminate writes a checkpoint covering live events", %{store: store} do
    seed(store, 1, 10)
    {h, _} = start(store)
    seed(store, 11, 15)
    :ok = ToolHandler.checkpoint_now(h)
    stop(h)
    {h, r} = start(store)
    assert %{from: :checkpoint, events: 0} = r
    stop(h)
  end

  test "a corrupt, foreign or outdated checkpoint falls back to a full rebuild", %{store: store} do
    seed(store, 1, 20)
    {h, _} = start(store, checkpoint: false)
    full = ToolHandler.projection(h)
    stop(h)

    bad = [
      :garbage,
      {:tool_handler_ckpt, 999, nil, %{}, MapSet.new()},
      {:tool_handler_ckpt, 1, "old-projection-md5", %{}, MapSet.new()}
    ]

    for term <- bad do
      :ok = EventStore.checkpoint_put(store, @key, 20, term) |> ok()
      {h, r} = start(store)
      assert %{from: :full, events: 20} = r, inspect(term)
      assert ToolHandler.projection(h) == full
      stop(h)
    end

    # undecodable bytes
    :ok = EventStore.checkpoint_put(store, @key, 20, :x) |> ok()
    {:ok, _} = EventStore.Reader.q(store, "UPDATE checkpoints SET term = x'00ff13' WHERE topic = ?1", [@key], 5_000)
    {h, r} = start(store)
    assert %{from: :full, events: 20} = r
    assert ToolHandler.projection(h) == full
    stop(h)
  end

  defp ok(:ok), do: :ok
  defp ok({:ok, _}), do: :ok
  defp ok(other), do: other
end
