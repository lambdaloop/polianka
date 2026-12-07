defmodule Polianka.Tools.Hub.InlineBlobStoreTest do
  # A table on hub_result is written to the topic's own store when no test seam is set (production):
  # before this, the blob went to the default event store, which a topic with its own file never runs.
  use ExUnit.Case, async: false
  alias Polianka.Tools.Hub
  alias Polianka.Tools.Hub.Inline
  alias Polianka.Topic.Store

  @moduletag :tmp_dir
  @topic "tp_inl_blob_store"

  @store :inline_blob_store_test

  setup %{tmp_dir: dir} do
    opts = [
      path: Path.join(dir, "topic.db"),
      name: @store,
      segment_ms: nil,
      disk_ms: nil,
      backup_hour: nil,
      lock_wait: 2_000
    ]

    start_supervised!(%{id: @store, start: {Polianka.EventStore, :start_link, [opts]}})
    Polianka.Config.delete_test(:test_blob_store)
    :ok = Store.put_file(@topic, @store)
    on_exit(fn -> Store.put_core(@topic) end)
    {:ok, store: @store}
  end

  defp proj do
    at = "2024-11-20T00:00:00Z"

    hello = %{
      "id" => "hello",
      "seq" => 0,
      "rowid" => 0,
      "type" => "topic.hello",
      "topic" => @topic,
      "ts" => at,
      "received_at" => at,
      "payload" => %{"topic" => %{"id" => @topic, "name" => "t", "root_session" => "s_root", "host" => "h"}}
    }

    Polianka.Projection.apply(Polianka.Projection.new(), hello)
  end

  defp ctx(req),
    do: Hub.ctx(%{"req_id" => req, "session_id" => "s_c", "topic" => @topic}, @topic, proj())

  test "the blob store is the topic's own store when no test seam is set", %{store: store} do
    assert Inline.blob_store(@topic) == store
  end

  test "a table on hub_result is stored in the topic's own store", %{store: store} do
    a = %{"claim" => "c", "table" => %{"columns" => ["x"], "rows" => [[1]]}}
    assert {:ok, evs, _} = Hub.build("hub_result", a, ctx("01JD5Z8K7Q0000000000000002"))
    [%{"blob" => "sha256:" <> sha}] = payload(evs, "result.created")["post"]["attachments"]
    assert Polianka.Blobs.exists?(sha, store: store)
  end

  test "a topic whose own store cannot be reached fails the call with the store error" do
    :ok = Store.put_file(@topic, :no_such_topic_store)
    a = %{"claim" => "c", "table" => %{"columns" => ["x"], "rows" => [[1]]}}

    assert {:error, "hub_result: could not store the attachment" <> _} =
             Hub.build("hub_result", a, ctx("01JD5Z8K7Q0000000000000003"))
  end

  defp payload(events, type), do: Enum.find(events, &(&1["type"] == type))["payload"]
end
