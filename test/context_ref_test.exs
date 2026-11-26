defmodule Polianka.ContextRefTest do
  use ExUnit.Case, async: true
  alias Polianka.ContextRef, as: C

  test "strip drops plain and sized labels and the whitespace before them" do
    assert C.strip("done [context-ref: m00175]") == "done"
    assert C.strip("a [context-ref: m12 · 8.2K bash] b") == "a b"
    assert C.strip("x\n\n[context-ref: m1]\n[context-ref: m2 · 2.0K user]\n") == "x"

    assert C.strip("talks about [context-ref] and [context-ref: mx]") ==
             "talks about [context-ref] and [context-ref: mx]"

    assert C.strip(nil) == nil
  end

  defp stream(chunks) do
    {out, held} =
      Enum.reduce(chunks, {"", ""}, fn ch, {acc, h} ->
        {s, h} = C.push(h, ch)
        {acc <> s, h}
      end)

    out <> C.flush(held)
  end

  test "streaming: a label cut at every position is dropped, ordinary text is kept" do
    for text <- [
          "hello [context-ref: m00175] world",
          "ok [context-ref: m9 · 4.2K bash] next",
          "tail [context-ref: m00042 · 2.1K user]"
        ] do
      want = C.strip(text)
      g = String.graphemes(text)

      for i <- 1..(length(g) - 1) do
        {a, b} = Enum.split(g, i)
        assert stream([Enum.join(a), Enum.join(b)]) == want, "cut at #{i}: #{text}"
      end

      assert stream(Enum.map(g, & &1)) == want
    end

    assert stream(["see [cont", "ext] here"]) == "see [context] here"
    assert stream(["array[0", "] = 1"]) == "array[0] = 1"
  end

  test "the held tail stays short" do
    {_, held} = C.push("", "x " <> String.duplicate("y", 500) <> " [context-ref: m1")
    assert String.length(held) < 90
  end
end
