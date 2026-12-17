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

  test "inline tables parse, nest arrays and tables, and keep ,{} inside quoted values" do
    assert {:ok, %{"m" => %{"jcode" => ["/a", "/b"], "my topic" => [], "n" => %{"x" => 1}}}} =
             Toml.parse(~S(m = { jcode = ["/a", "/b"], "my topic" = [], n = { x = 1 } }))

    assert {:ok, %{"m" => %{"k" => "a,{b}=c", "q" => ~S(x"y)}}} = Toml.parse(~S(m = { k = "a,{b}=c", q = "x\"y" }))
    assert {:ok, %{"m" => %{}}} = Toml.parse("m = {}")
    assert {:ok, %{"a" => [[1, 2], [3]]}} = Toml.parse("a = [[1, 2], [3]]")
    assert {:error, "line 1: unterminated inline table"} = Toml.parse("m = { a = 1")
    assert {:error, "line 1: bad inline table entry" <> _} = Toml.parse("m = { a }")
  end

  test "maps encode as inline tables that parse back" do
    m = %{"jcode" => ["/src/a", "/src/b"], "my topic" => ["/c"], "e" => %{}}
    text = Toml.put("", "project_root_suggestions", m)
    assert text =~ ~s(project_root_suggestions = { e = {}, jcode = ["/src/a", "/src/b"], "my topic" = ["/c"] })
    assert {:ok, %{"project_root_suggestions" => ^m}} = Toml.parse(text)
  end
end
