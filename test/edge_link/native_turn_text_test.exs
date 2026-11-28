defmodule Polianka.EdgeLink.NativeTurnTextTest do
  # a turn without any text must not report the previous turn's text as its outcome
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native.Turn

  test "a later turn with no text has no last_text" do
    t = Turn.new()

    t =
      Enum.reduce([%{"ev" => "text_delta"}, %{"ev" => "text_done", "text" => "first answer"}], t, &Turn.observe(&2, &1))

    {s1, t} = Turn.finish(t, %{"ev" => "turn_done"})
    assert s1["last_text"] == "first answer"

    t = Turn.observe(t, %{"ev" => "tool_start", "name" => "bash"})
    {s2, _} = Turn.finish(t, %{"ev" => "turn_done"})
    assert s2["last_text"] == nil
  end

  test "a turn that starts after an aborted one does not inherit its text" do
    t = Turn.observe(Turn.new(), %{"ev" => "text_delta"})
    t = Turn.observe(t, %{"ev" => "text_done", "text" => "partial"})
    {_, t} = Turn.finish(t, %{"ev" => "turn_stopped"})
    t = Turn.observe(t, %{"ev" => "user"})
    assert t.last_text == nil
  end
end
