defmodule PoliankaWeb.CacheHitTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.SessionLive

  defp e(id, ord, usage), do: %{entry_id: id, ord: ord, body: %{entry_id: id, kind: "assistant_text", usage: usage}}

  test "last request and loaded-window cache hit from transcript usage" do
    us =
      SessionLive.cache_track(%{}, [
        e("a", 1, %{"cost_usd" => 0.1, "total_tokens" => 100, "input" => 100, "cache_read" => 0, "cache_write" => 900}),
        e("b", 2, %{"cost_usd" => 0.1, "total_tokens" => 100, "input" => 10, "cache_read" => 870, "cache_write" => 120}),
        e("c", 3, %{"cost_usd" => 0.1, "total_tokens" => 100})
      ])

    c = SessionLive.cache_stat(us)
    assert c.pct == 87 and c.read == 870 and c.prompt == 1000
    assert c.n == 2 and c.all_read == 870 and c.all_prompt == 2000 and c.all_pct == 44
  end

  test "no cache fields: nothing shown" do
    assert SessionLive.cache_stat(
             SessionLive.cache_track(%{}, [e("c", 3, %{"cost_usd" => 0.1, "total_tokens" => 100})])
           ) == nil
  end

  test "a re-delivered entry is counted once" do
    u = %{"input" => 10, "cache_read" => 90}
    us = SessionLive.cache_track(SessionLive.cache_track(%{}, [e("a", 1, u)]), [e("a", 1, u)])
    assert SessionLive.cache_stat(us).n == 1
  end
end
