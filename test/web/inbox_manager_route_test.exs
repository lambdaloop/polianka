defmodule PoliankaWeb.InboxManagerRouteTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.InboxLive

  @item %{"source_type" => "ask", "source_id" => "b1", "id" => "i1"}

  test "a publish the approval mode routes to the manager gets no Decide card" do
    ask = %{"irreversible_class" => "publish", "blocking" => 1, "access" => %{"route" => "manager"}}
    assert InboxLive.card_type(@item, ask) == nil
  end

  test "a top-level manager route also gets no Decide card" do
    ask = %{"irreversible_class" => "upload", "blocking" => 1, "route" => "manager"}
    assert InboxLive.card_type(@item, ask) == nil
  end

  test "a publish with no manager route stays a Decide card" do
    ask = %{"irreversible_class" => "publish", "blocking" => 1, "access" => nil}
    assert InboxLive.card_type(@item, ask) == :decide
  end

  test "an access approval is still an approve card" do
    ask = %{"irreversible_class" => "access", "access" => %{"op" => "start"}}
    assert InboxLive.card_type(@item, ask) == :approve
  end

  test "sections leave a manager-routed publish out of the Decide list" do
    ask = %{"irreversible_class" => "publish", "blocking" => 1, "access" => %{"route" => "manager"}, "id" => "b1"}
    item = Map.put(@item, "type", InboxLive.card_type(@item, ask))
    sections = InboxLive.sections([item], [], %{}, 0)
    assert sections.decide == []

    plain = %{"irreversible_class" => "publish", "blocking" => 1, "id" => "b2"}
    kept = Map.put(@item, "type", InboxLive.card_type(@item, plain))
    assert [_] = InboxLive.sections([kept], [], %{}, 0).decide
  end
end
