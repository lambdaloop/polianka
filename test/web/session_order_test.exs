defmodule PoliankaWeb.SessionOrderTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive.Order

  # rows as [{dom_id, key}], oldest first
  @shown [{"a", 1}, {"b", 2}, {"d", 4}]

  test "a late row goes to its index among the shown rows, with no reset" do
    assert {2, [{"a", 1}, {"b", 2}, {"c", 3}, {"d", 4}]} = Order.place(@shown, "c", 3, nil)
  end

  test "a row newer than every shown row appends (no index)" do
    assert {nil, [{"a", 1}, {"b", 2}, {"d", 4}, {"e", 5}]} = Order.place(@shown, "e", 5, nil)
  end

  test "a row with the same key as a shown row goes after it" do
    assert {2, [{"a", 1}, {"b", 2}, {"x", 2}, {"d", 4}]} = Order.place(@shown, "x", 2, nil)
  end

  test "a row older than the first shown row goes to index 0" do
    assert {0, [{"z", 0}, {"a", 1}, {"b", 2}, {"d", 4}]} = Order.place(@shown, "z", 0, nil)
  end

  test "a negative limit prunes the oldest rows once the list passes it, as the client does" do
    shown = [{"a", 1}, {"b", 2}, {"d", 4}]
    assert {nil, [{"d", 4}, {"e", 5}]} = Order.place(shown, "e", 5, -2)
  end

  test "a limit larger than the list prunes nothing" do
    assert {nil, [{"a", 1}, {"b", 2}, {"d", 4}, {"e", 5}]} = Order.place(@shown, "e", 5, -1000)
  end

  test "a row without an ord takes the key of the row before it" do
    assert Order.key(%{"entry_id" => "t"}, 7) == 7
    assert Order.key(%{ord: 3}, 7) == 3
    assert Order.key(%{"ord" => 9}, 7) == 9
  end

  test "a row with a non-number ord takes the key of the row before it" do
    assert Order.key(%{ord: nil}, 7) == 7
    assert Order.key(%{ord: "x"}, 7) == 7
  end
end
