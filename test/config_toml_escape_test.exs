defmodule Polianka.ConfigTomlEscapeTest do
  use ExUnit.Case, async: true
  alias Polianka.Config.Toml

  test "a quote escaped inside a string does not end it, so a # after it stays in the value" do
    assert {:ok, %{"k" => ~S(a"b # c)}} = Toml.parse(~S(k = "a\"b # c"))
  end

  test "an escaped backslash right before the closing quote still closes the string" do
    assert {:ok, %{"k" => "a\\", "n" => 1}} = Toml.parse("k = \"a\\\\\" # trailing\nn = 1")
  end

  test "strings with tab, newline, quote, backslash and hash survive put and parse" do
    value = "a\tb\nc\"d\\e # f"
    text = Toml.put("", "k", value)
    assert {:ok, %{"k" => ^value}} = Toml.parse(text)
  end

  test "unicode escapes decode and bad ones stay as written" do
    assert {:ok, %{"k" => "é"}} = Toml.parse(~S(k = "\u00e9"))
    assert {:ok, %{"k" => "x\\ud800"}} = Toml.parse(~S(k = "x\ud800"))
  end

  test "arrays of strings with escaped quotes and commas split correctly" do
    assert {:ok, %{"k" => ["a\",b", "c"]}} = Toml.parse(~S(k = ["a\",b", "c"]))
  end
end
