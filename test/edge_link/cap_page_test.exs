defmodule Polianka.EdgeLink.CapPageTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Client

  defp row(i, n), do: %{"seq" => i, "ev" => %{"ev" => "x", "session_id" => "s", "text" => String.duplicate("a", n)}}
  defp size(rows), do: byte_size(JSON.encode!(rows))

  test "pages are split by bytes and always make progress" do
    rows = for i <- 1..10, do: row(i, 1_000)
    page = Client.cap_page(rows, 3_500)
    assert length(page) in 2..3 and size(page) <= 3_500
    assert Client.cap_page(rows, 1_000_000) == rows
  end

  test "a single oversized event is truncated, never resent whole" do
    [r | _] = Client.cap_page([row(1, 50_000), row(2, 10)], 4_000)
    assert r["seq"] == 1 and r["ev"]["text"] =~ "truncated" and size([r]) <= 4_000
  end

  test "an oversized event with no long string is stubbed" do
    big = %{"seq" => 1, "ev" => %{"ev" => "x", "parts" => for(i <- 1..5_000, do: i)}}
    [r] = Client.cap_page([big], 2_000)
    assert r["seq"] == 1 and r["ev"]["truncated"] == true and size([r]) <= 2_000
  end
end
