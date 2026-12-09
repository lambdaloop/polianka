defmodule PoliankaWeb.WarmClaimTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.PageCache

  test "one prefetch fetch per session at a time, and a click can see it running" do
    nid = "warm-claim-#{System.unique_integer([:positive])}"

    refute PageCache.warming?(nid)
    assert PageCache.warm_claim(nid)
    assert PageCache.warming?(nid)
    refute PageCache.warm_claim(nid)

    PageCache.warm_release(nid)
    refute PageCache.warming?(nid)
    assert PageCache.warm_claim(nid)
    PageCache.warm_release(nid)
  end

  test "another session is not blocked by a running prefetch" do
    a = "warm-a-#{System.unique_integer([:positive])}"
    b = "warm-b-#{System.unique_integer([:positive])}"

    assert PageCache.warm_claim(a)
    assert PageCache.warm_claim(b)
    PageCache.warm_release(a)
    PageCache.warm_release(b)
  end
end
