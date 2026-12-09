defmodule Polianka.Watches.WakeSteerTest do
  @moduledoc "A watch wake steers a running turn for results, status and failures; other kinds stay follow-ups."
  use ExUnit.Case, async: true
  alias Polianka.Watches.Core
  alias Polianka.Watches.Wake

  defp steer?(kind) do
    {_, _, _, steer} = Wake.compose([%{id: "w1", kind: kind, text: "t", at: 1}], &Core.wake_order/1)
    steer
  end

  test "result and status wakes steer: done, near_limit, expired" do
    assert steer?("done")
    assert steer?("near_limit")
    assert steer?("expired")
  end

  test "failure kinds keep steering" do
    for kind <- ["failed", "stalled", "idle", "error", "broken", "unmatched"], do: assert(steer?(kind))
  end

  test "other kinds stay follow-ups" do
    refute steer?("progress")
  end

  test "one steer kind in a batch makes the whole batch a steer" do
    items = [%{id: "w1", kind: "done", text: "a", at: 1}, %{id: "w2", kind: "progress", text: "b", at: 2}]
    {_, _, _, steer} = Wake.compose(items, &Core.wake_order/1)
    assert steer
  end
end
