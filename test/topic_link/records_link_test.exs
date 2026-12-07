defmodule Polianka.TopicLink.RecordsLinkTest do
  # lane G (G6b): a topic node reads the hub-home records it owns and writes their seen halves back over the link
  use ExUnit.Case, async: false
  alias Polianka.Records.{ReconcilerKit, Store}
  alias Polianka.TopicLink.{Proto, RecordsLink}

  setup do
    store = ReconcilerKit.start_store(:event_store)
    {:ok, _} = Store.want(store, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{"who" => "a"})
    {:ok, _} = Store.want(store, "hub", "grant", "g2", topic: "t2", owner: "node:t2", data: %{"who" => "b"})
    {:ok, store: store}
  end

  test "records_since gives the node's own records only", %{store: s} do
    assert {:ok, %{"records" => [r], "cursor" => c}} = RecordsLink.serve(s, "t1", "records_since", %{"cursor" => 0})
    assert %{"kind" => "grant", "id" => "g1", "owner" => "node:t1", "data" => %{"who" => "a"}} = r
    assert is_integer(c)
    assert {:ok, %{"records" => []}} = RecordsLink.serve(s, "t1", "records_since", %{"cursor" => c})

    assert {:ok, %{"records" => []}} =
             RecordsLink.serve(s, "t1", "records_since", %{"cursor" => 0, "kinds" => ["page_access"]})

    assert {:error, "not yours: node:t2"} =
             RecordsLink.serve(s, "t1", "records_since", %{"cursor" => 0, "owner" => "node:t2"})

    assert {:error, "bad cursor"} = RecordsLink.serve(s, "t1", "records_since", %{"cursor" => -1})
  end

  test "records_see writes seen halves as the node, refuses others", %{store: s} do
    items = [
      %{"kind" => "grant", "id" => "g1", "seen_version" => 1, "state" => "ok", "reason" => "granted"},
      %{"kind" => "grant", "id" => "nope", "seen_version" => 1, "state" => "ok", "reason" => "x"}
    ]

    assert {:ok, %{"acked" => ["grant:g1"], "refused" => [%{"ref" => "grant:nope"}]}} =
             RecordsLink.serve(s, "t1", "records_see", %{"writer" => "node:t1", "items" => items})

    assert %{state: "ok", seen_version: 1, writer: "node:t1"} = Store.get(s, "grant", "g1", "seen")

    assert {:error, "not yours: node:t2"} =
             RecordsLink.serve(s, "t1", "records_see", %{"writer" => "node:t2", "items" => []})

    # a node cannot answer for another node's record
    assert {:ok, %{"acked" => [], "refused" => [_]}} =
             RecordsLink.serve(s, "t1", "records_see", %{
               "writer" => "node:t1",
               "items" => [%{"kind" => "grant", "id" => "g2", "seen_version" => 1, "state" => "ok", "reason" => "x"}]
             })
  end

  test "unknown questions are errors", %{store: s} do
    assert {:error, "unknown question" <> _} = RecordsLink.serve(s, "t1", "drop_table", %{})
  end

  test "ask and answer frames round trip" do
    f = Proto.ask("a1", "records_since", %{"cursor" => 0})
    assert {:ok, %{"t" => "ask", "id" => "a1", "q" => "records_since"}} = f |> Proto.encode() |> Proto.decode()
    assert {:ok, %{"x" => 1}} = Proto.answer_result(Proto.answer("a1", {:ok, %{"x" => 1}}))
    assert {:error, "boom"} = Proto.answer_result(Proto.answer("a1", {:error, "boom"}))
  end
end
