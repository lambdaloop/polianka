defmodule Polianka.Topic.CheckpointFailureTest do
  use ExUnit.Case, async: true

  alias Polianka.Topic.Restore

  defmodule FailingStore do
    @moduledoc false
    def checkpoint_put(_, _, _, _), do: raise("disk full")
  end

  defmodule OkStore do
    @moduledoc false
    def checkpoint_put(_, _, _, _), do: :ok
  end

  @moduletag :capture_log

  defp st(store) do
    proj = %{Polianka.Projection.new() | tables: Polianka.Projection.Store.new(:ets.new(:ckpt, [:set]))}

    %{
      proj: proj,
      ingest: %{},
      host: %{},
      native: %{},
      commands: %{},
      deleted: %{},
      store: store,
      store_name: :none,
      topic: "t_ckpt",
      seq: 7,
      since_ckpt: 200
    }
  end

  test "B231: a failed checkpoint write is not counted as a checkpoint" do
    out = Restore.checkpoint(st(FailingStore))
    assert out.since_ckpt > 0 and out.since_ckpt < 200
    # the next attempt comes after a short run of events, not on every event
    assert Restore.maybe_checkpoint(%{out | since_ckpt: out.since_ckpt - 1}).since_ckpt == out.since_ckpt - 1
  end

  test "a successful checkpoint resets the counter" do
    assert Restore.checkpoint(st(OkStore)).since_ckpt == 0
  end
end
