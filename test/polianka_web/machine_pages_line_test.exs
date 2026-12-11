defmodule Polianka.Machine.PagesLineTest do
  # the request line a web send puts on a topic node's cli.sock: whatever the message holds comes out byte for byte
  use ExUnit.Case, async: true
  alias Polianka.Machine.Pages

  defp round_trip(op) do
    line = Pages.line(op)
    refute String.contains?(line, "\n")
    assert {:ok, %{"verb" => "page", "call" => call}} = JSON.decode(line)
    call |> Base.decode64!() |> :erlang.binary_to_term([:safe])
  end

  @nasty [
    "",
    " ",
    "plain",
    ~s("quoted" and 'single' and \\back\\slash and \\n and \\u00e9),
    "line one\nline two\r\nline three\ttabbed",
    "nul \0 byte and \e escape and \x7f del",
    "emoji 😀👨‍👩‍👧‍👦 flags 🇨🇭 combining e\u0301 rtl \u202e override zero\u200bwidth bom \ufeff",
    "{\"json\": [1, 2, {\"x\": null}]} and </script> and <!-- and ]]> and %s %{} \#{interp}",
    "SELECT * FROM t; -- ' OR 1=1",
    <<0xFF, 0xFE, 0xC3, 0x28, 0xA0, 0xA1>>,
    "ok then bad " <> <<0xE2, 0x82>>,
    "\u2028 line sep \u2029 para sep",
    String.duplicate("a", 9_216),
    String.duplicate("é", 9_216),
    String.duplicate("long line without a newline ", 40_000)
  ]

  test "a send op comes through the line unchanged, for every nasty string" do
    for text <- @nasty do
      op = {:send, "s_nid", text, [mode: :send, idem_key: "web-1"]}
      assert round_trip(op) == op
    end
  end

  test "random bytes and random unicode come through unchanged" do
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..200 do
      bytes = :rand.bytes(:rand.uniform(3_000))
      assert round_trip({:send, "n", bytes, []}) == {:send, "n", bytes, []}
      uni = for _ <- 1..:rand.uniform(300), into: "", do: <<random_codepoint()::utf8>>
      assert round_trip({:send, "n", uni, []}) == {:send, "n", uni, []}
    end
  end

  defp random_codepoint, do: Enum.random(Enum.random([0x20..0x7E, 0xA0..0xD7FF, 0xE000..0x10FFFF]))

  test "a line is much longer than the 9216 bytes a line-mode socket buffer held" do
    text = String.duplicate("x", 20_000)
    assert byte_size(Pages.line({:send, "n", text, []})) > 9_216
  end
end
