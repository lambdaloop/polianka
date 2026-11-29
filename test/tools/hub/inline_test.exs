defmodule Polianka.Tools.Hub.InlineTest do
  # hub_post/hub_result inline tables + markdown (TS tables.ts, markdown.ts, root.ts:2373-2412)
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub
  alias Polianka.Tools.Hub.Inline

  @moduletag :tmp_dir
  @topic "tp_inl"

  setup %{tmp_dir: dir} do
    {:ok, s} =
      Polianka.EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    Polianka.Config.put_test(:test_blob_store, s)
    {:ok, store: s}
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

  defp ctx,
    do: Hub.ctx(%{"req_id" => "01JD5Z8K7Q0000000000000001", "session_id" => "s_c", "topic" => @topic}, @topic, proj())

  defp payload(events, type), do: Enum.find(events, &(&1["type"] == type))["payload"]

  test "hub_post stores tables and markdown as attachments" do
    a = %{
      "takeaway" => "numbers",
      "tables" => [
        %{
          "title" => "Loss",
          "columns" => ["run", %{"name" => "loss", "better" => "lower"}],
          "rows" => [["a", 0.5], %{"run" => "b", "loss" => 0.3}]
        }
      ],
      "markdown" => %{"title" => "Notes", "body" => "Some *words* here.\n\n## Detail\n\nmore"}
    }

    assert {:ok, evs, %{"text" => text}} = Hub.build("hub_post", a, ctx())
    [t, m] = payload(evs, "post.created")["attachments"]
    assert t["kind"] == "table" and t["mime"] == "text/csv" and String.starts_with?(t["blob"], "sha256:")
    assert t["meta"]["table"]["rows"] == [["a", 0.5], ["b", 0.3]]
    assert t["meta"]["table"]["total_rows"] == 2
    assert m["kind"] == "markdown" and m["meta"]["title"] == "Notes" and m["meta"]["words"] > 3
    assert m["meta"]["doc"] == "dev/topics/#{@topic}/notes/notes.md"
    assert text =~ "| run | loss |"
  end

  test "hub_result stores tables on its post" do
    a = %{"claim" => "c", "table" => %{"columns" => ["x"], "rows" => [[1]]}}
    assert {:ok, evs, _} = Hub.build("hub_result", a, ctx())
    assert [%{"kind" => "table"}] = payload(evs, "result.created")["post"]["attachments"]
  end

  test "B177: an attachment whose blob cannot be stored fails the call instead of pointing at nothing" do
    [t] = Inline.tables(%{"table" => %{"title" => "x", "columns" => ["a"], "rows" => [[1]]}})

    assert [%{"kind" => "table"}] = Inline.table_attachments([t], "stem", store: false)

    Polianka.Config.put_test(:test_blob_store, :no_such_event_store)

    assert_raise ArgumentError, ~r/could not store the attachment/, fn ->
      Inline.table_attachments([t], "stem")
    end
  end

  test "bad tables and markdown are refused" do
    assert {:error, "hub_post: table.columns: duplicate name" <> _} =
             Hub.build("hub_post", %{"takeaway" => "t", "table" => %{"columns" => ["a", "a"], "rows" => []}}, ctx())

    assert {:error, "hub_result: table.rows[0]: 3 cells for 1 columns"} =
             Hub.build("hub_result", %{"claim" => "c", "table" => %{"columns" => ["a"], "rows" => [[1, 2, 3]]}}, ctx())

    assert {:error, "hub_post: markdown.body: empty"} =
             Hub.build("hub_post", %{"takeaway" => "t", "markdown" => " "}, ctx())
  end

  test "csv quotes" do
    assert Inline.csv(%{"columns" => [%{"name" => "a"}], "rows" => [["x,y"], [nil]]}) == "a\n\"x,y\"\n\n"
  end
end
