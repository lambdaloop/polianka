defmodule PoliankaWeb.TopicNoRootTest do
  use ExUnit.Case, async: true

  test "an offline topic whose root left long ago with live sessions shows stale with Relaunch" do
    old = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()
    t = %{"id" => "t1", "online" => false, "updated_at" => old}
    ss = [%{"id" => "s_root", "is_root" => true, "status" => "idle"}, %{"id" => "s_w", "status" => "working"}]
    assert %{kind: "no_root", tip: tip} = PoliankaWeb.TopicLive.no_root(t, ss)
    assert tip =~ "1 live session"
    assert PoliankaWeb.TopicLive.no_root(Map.put(t, "online", true), ss) == nil
    assert PoliankaWeb.TopicLive.no_root(t, [hd(ss)]) == nil
  end
end
