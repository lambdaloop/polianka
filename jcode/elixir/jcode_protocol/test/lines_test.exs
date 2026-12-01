defmodule JcodeProtocol.LinesTest do
  use ExUnit.Case, async: true

  alias JcodeProtocol.{Frame, Lines}

  @mib 1_048_576

  test "a frame split across reads comes out whole, the rest stays buffered" do
    line = Frame.encode!(Frame.req("r-1", "ping"))
    {a, b} = String.split_at(line, 7)

    assert {:ok, [], buf} = Lines.feed(Lines.new(), a)
    assert buf.rest == a
    assert {:ok, [%Frame{kind: :req, id: "r-1", type: "ping"}], buf} = Lines.feed(buf, b)
    assert buf.rest == ""
  end

  test "several frames in one read, plus a partial one" do
    one = Frame.encode!(Frame.ok("r-1"))
    two = Frame.encode!(Frame.ev("jcode.state", %{"state" => "ready"}))
    partial = ~s({"v":1,"ki)

    assert {:ok, [%Frame{kind: :res}, %Frame{kind: :ev}], buf} = Lines.feed(Lines.new(), one <> two <> partial)
    assert buf.rest == partial
  end

  test "byte-at-a-time feeding yields the same frames" do
    data = Frame.encode!(Frame.ok("r-1")) <> Frame.encode!(Frame.req("r-2", "task.list", %{"session_id" => "s"}))

    {frames, buf} =
      for <<byte <- data>>, reduce: {[], Lines.new()} do
        {acc, buf} ->
          {:ok, frames, buf} = Lines.feed(buf, <<byte>>)
          {acc ++ frames, buf}
      end

    assert [%Frame{id: "r-1"}, %Frame{id: "r-2", type: "task.list"}] = frames
    assert buf.rest == ""
  end

  test "CRLF and empty lines are tolerated" do
    assert {:ok, [_], _} =
             Lines.feed(Lines.new(), "\n\r\n" <> String.trim_trailing(Frame.encode!(Frame.ok("a"))) <> "\r\n")
  end

  test "a line over 1 MiB is refused, exactly 1 MiB is accepted" do
    pad = fn n -> ~s({"v":1,"kind":"ev","type":"x","body":{"p":") <> String.duplicate("a", n) <> ~s("}}) end
    overhead = byte_size(pad.(0))

    exact = pad.(@mib - overhead)
    assert byte_size(exact) == @mib
    assert {:ok, [%Frame{}], _} = Lines.feed(Lines.new(), exact <> "\n")
    assert {:ok, %Frame{}} = Frame.decode(exact)

    over = pad.(@mib - overhead + 1)
    assert {:error, :frame_too_large} = Lines.feed(Lines.new(), over <> "\n")
    assert {:error, :frame_too_large} = Frame.decode(over)
    assert {:error, :frame_too_large} = Frame.encode(Frame.ev("x", %{"p" => String.duplicate("a", @mib)}))
  end

  test "a partial line growing past the cap is refused before its newline arrives" do
    assert {:ok, [], buf} = Lines.feed(Lines.new(), String.duplicate("a", @mib))
    assert {:error, :frame_too_large} = Lines.feed(buf, "a")
  end

  test "a bad line is reported" do
    assert {:error, {:bad_line, {:invalid_json, _}}} = Lines.feed(Lines.new(), "nope\n")
  end

  test "split/2 returns raw lines" do
    assert {:ok, ["a", "b"], %Lines{rest: "c"}} = Lines.split(Lines.new(), "a\nb\nc")
    assert {:error, :frame_too_large} = Lines.split(Lines.new(4), "12345\n")
  end
end
