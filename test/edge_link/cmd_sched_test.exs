defmodule Polianka.EdgeLink.CmdSchedTest do
  @moduledoc """
  B-edge: topic commands (no node, but a topic) run beside other topics instead of as `:global` barriers.
  """
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.CmdSched

  defp q(cmds), do: Enum.with_index(cmds, fn c, i -> {"c#{i}", c} end)
  defp pick(cmds, running), do: with({{id, _}, _key, _rest} <- CmdSched.next(q(cmds), running, 16), do: id)

  test "keys: node, topic, global" do
    assert CmdSched.key(%{"op" => "x", "node" => "n1"}) == {:node, "n1", nil}
    assert CmdSched.key(%{"op" => "x", "session" => "s1", "topic" => "t1"}) == {:node, "s1", "t1"}
    assert CmdSched.key(%{"op" => "close_topic", "topic" => "t1"}) == {:topic, "t1"}
    assert CmdSched.key(%{"op" => "x", "args" => %{"topic" => "t2"}}) == {:topic, "t2"}
    assert CmdSched.key(%{"op" => "x"}) == :global
    assert CmdSched.key(nil) == :global
  end

  test "a close_topic of topic B starts while a node command of topic A and a close_topic of A run" do
    close_b = %{"op" => "close_topic", "topic" => "b"}
    assert pick([close_b], [{:node, "s1", "a"}, {:topic, "a"}]) == "c0"
  end

  test "topic commands of one topic keep their order, and wait for running ones of that topic" do
    a1 = %{"op" => "topic_attach", "topic" => "a"}
    a2 = %{"op" => "close_topic", "topic" => "a"}
    b1 = %{"op" => "topic_attach", "topic" => "b"}
    assert pick([a1, a2, b1], [{:topic, "a"}]) == "c2"
    assert pick([a2], [{:node, "s1", "a"}]) == nil
    assert pick([a1, a2], []) == "c0"
    assert {{"c0", _}, _, [{"c1", _}]} = CmdSched.next(q([a1, a2]), [], 16)
  end

  test "a node command of a topic waits for the earlier topic command, other topics do not" do
    attach = %{"op" => "topic_attach", "topic" => "a"}
    start_a = %{"op" => "start", "node" => "s1", "topic" => "a"}
    start_b = %{"op" => "start", "node" => "s2", "topic" => "b"}
    assert pick([attach, start_a], [{:topic, "a"}]) == nil
    assert pick([start_a, start_b], [{:topic, "a"}]) == "c1"
  end

  test "one node stays serial, other nodes side by side" do
    a = %{"op" => "x", "node" => "n1"}
    assert pick([a], [{:node, "n1", nil}]) == nil
    assert pick([a, %{"op" => "x", "node" => "n2"}], [{:node, "n1", nil}]) == "c1"
  end

  test "a command with neither node nor topic is still a barrier" do
    g = %{"op" => "x"}
    n = %{"op" => "x", "node" => "n1"}
    t = %{"op" => "close_topic", "topic" => "a"}
    assert pick([g], [{:node, "n1", nil}]) == nil
    assert pick([g, n], []) == "c0"
    assert pick([n, g, t], [{:node, "n9", nil}]) == "c0"
    assert pick([g, n, t], [{:node, "n9", nil}]) == nil
    assert pick([n, t], [:global]) == nil
  end

  test "a running key of the old shape (bare node id) holds topic commands of every topic" do
    assert pick([%{"op" => "close_topic", "topic" => "b"}], ["s1"]) == nil
    assert pick([%{"op" => "x", "node" => "s2"}], ["s1"]) == "c0"
    assert pick([%{"op" => "x", "node" => "s1"}], ["s1"]) == nil
  end

  test "at most max run at once" do
    cmds = for i <- 1..3, do: %{"op" => "x", "node" => "n#{i}"}
    assert CmdSched.next(q(cmds), [{:node, "z", nil}, {:node, "y", nil}], 2) == nil
  end
end
