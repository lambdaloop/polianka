defmodule Polianka.TopicLink.ProtoTest do
  # architecture B3b: the frames of the topic link, shared with the hub side (B4)
  use ExUnit.Case, async: true
  alias Polianka.TopicLink.Proto

  defp roundtrip(frame), do: frame |> Proto.encode() |> Proto.decode()

  test "hello carries proto, mode, epochs, schema version, positions and release" do
    f = Proto.hello(%{topic: "t1", home: "h1", head_seq: 9, acked_seq: 4, release: "abc", node_epoch: 7})
    assert {:ok, back} = roundtrip(f)
    assert back["t"] == "hello"
    assert back["proto"] == Proto.proto_version()
    assert back["mode"] == "normal"
    assert %{"topic" => "t1", "home" => "h1", "head_seq" => 9, "acked_seq" => 4, "release" => "abc"} = back
    assert back["window_epoch"] == 0 and back["schema_version"] == 1 and back["node_epoch"] == 7
  end

  test "hello takes an optional token and validates with or without it" do
    plain = Proto.hello(%{topic: "t", home: "h"})
    refute Map.has_key?(plain, "token")
    assert {:ok, %{"token" => "tk"}} = roundtrip(Proto.hello(%{topic: "t", home: "h", token: "tk"}))
    assert {:ok, _} = roundtrip(plain)
  end

  test "every builder yields a frame that validates" do
    frames = [
      Proto.hello(%{topic: "t", home: "h"}),
      Proto.welcome("t", %{"acked_seq" => 3}),
      Proto.nack("proto"),
      Proto.events("t", 1, [%{"seq" => 1}]),
      Proto.ack(5, ["res:c1"]),
      Proto.status("t", %{"sessions" => 2}),
      Proto.cmds([%{"id" => "c1"}]),
      Proto.cmd_result("c1", "delivered", %{"ok" => true}),
      Proto.catalog(3, []),
      Proto.blob_get("ab"),
      Proto.blob("ab", "AAAA"),
      Proto.topic_register("t", "h"),
      Proto.append("a1", [%{"id" => "x"}]),
      Proto.appended("a1", %{"seqs" => [3]}),
      Proto.live("s1", %{"ev" => "text_delta", "text" => "hi"}),
      Proto.blob_put("ab12"),
      Proto.ask("k1", "copy_sum", %{"upto" => 3}),
      Proto.answer("k1", {:ok, %{"count" => 3}})
    ]

    assert Enum.sort(Enum.map(frames, & &1["t"])) == Enum.sort(Proto.types())
    for f <- frames, do: assert({:ok, _} = roundtrip(f))
  end

  test "hello carries the capabilities of the node, none by default" do
    assert {:ok, %{"caps" => ["append"]}} = roundtrip(Proto.hello(%{topic: "t", home: "h", caps: ["append"]}))
    assert {:ok, %{"caps" => []}} = roundtrip(Proto.hello(%{topic: "t", home: "h"}))
  end

  test "validation names what is wrong" do
    assert {:error, :bad_json} = Proto.decode("{nope")
    assert {:error, :not_a_frame} = Proto.decode("[1]")
    assert {:error, {:unknown_type, "dance"}} = Proto.decode(~s({"t":"dance"}))
    assert {:error, {:missing, "events", ["from_seq", "events"]}} = Proto.decode(~s({"t":"events","topic":"t"}))
    assert {:error, {:bad_mode, "loud"}} = roundtrip(%{Proto.hello(%{topic: "t", home: "h"}) | "mode" => "loud"})
    assert {:error, {:bad_reason, "nope"}} = Proto.decode(~s({"t":"nack","reason":"nope"}))
  end

  test "a hub supports this proto and the one before it" do
    n = Proto.proto_version()
    assert Proto.supported?(n)
    refute Proto.supported?(n + 1)
    refute Proto.supported?(nil)
    refute Proto.supported?(0)
  end

  test "a proto nack tells the user to rerun pjcode" do
    assert Proto.nack("proto")["text"] == "update: rerun pjcode"
    assert Proto.nack("not_home")["reason"] == "not_home"
  end

  test "cmd_result and topic_register carry ids the outbox dedupes on" do
    assert Proto.cmd_result("c9", "failed", "boom")["id"] == "res:c9"
    assert Proto.topic_register("t7", "h")["id"] == "reg:t7"
  end
end
