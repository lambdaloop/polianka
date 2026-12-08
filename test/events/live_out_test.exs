defmodule Polianka.Events.LiveOutTest do
  use ExUnit.Case, async: false
  alias Polianka.Events.LiveOut
  alias Polianka.Session.Delta

  setup do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  test "nobody registered: relay does nothing" do
    assert LiveOut.relay("s1", %{"ev" => "text_delta", "text" => "x"}) == :ok
  end

  test "text and tool events go to the registered process, other events do not" do
    assert LiveOut.register() == :ok
    LiveOut.relay("s1", %{"ev" => "text_delta", "text" => "x"})
    LiveOut.relay("s1", %{"ev" => "tool_start", "call_id" => "c"})
    LiveOut.relay("s1", %{"ev" => "status"})
    assert_receive {:live, "s1", %{"text" => "x"}}
    assert_receive {:live, "s1", %{"call_id" => "c"}}
    refute_receive {:live, _, %{"ev" => "status"}}, 50
  end

  test "a turn-end event is relayed by kind only, so the page closes its live draft" do
    assert LiveOut.register() == :ok
    LiveOut.relay("s1", %{"ev" => "text_done", "text" => "full reply"})
    LiveOut.relay("s1", %{"ev" => "turn_done"})
    assert_receive {:live, "s1", %{"ev" => "text_done"} = done}
    refute Map.has_key?(done, "text")
    assert_receive {:live, "s1", %{"ev" => "turn_done"}}
  end

  test "a link that does not keep up loses events instead of piling them up" do
    assert LiveOut.register() == :ok
    for _ <- 1..600, do: send(self(), :filler)
    LiveOut.relay("s1", %{"ev" => "text_delta", "text" => "late"})
    refute_received {:live, _, _}
  end

  test "the session's coalesced text delta is relayed once flushed" do
    assert LiveOut.register() == :ok
    d = Delta.add(%{id: "s2"}, %{"payload" => %{"text" => "hello"}})
    Delta.flush(d)
    assert_receive {:live, "s2", %{"ev" => "text_delta", "text" => "hello"}}
  end
end
