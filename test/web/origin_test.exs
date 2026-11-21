defmodule PoliankaWeb.OriginTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.Origin

  test "own host names pass in any scheme or port, others fail" do
    {:ok, h} = :inet.gethostname()
    short = h |> to_string() |> String.split(".") |> hd()
    assert Origin.check(URI.parse("https://#{short}.tail1.ts.net:10000"))
    assert Origin.check(URI.parse("http://#{short}.example.org:8452"))
    assert Origin.check(URI.parse("http://127.0.0.1:8453"))
    refute Origin.check(URI.parse("https://evil.example.com"))
    refute Origin.check(URI.parse("https://#{short}x.example.com"))
    refute Origin.check(URI.parse("null"))
  end
end
