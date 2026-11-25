defmodule Polianka.Edge.TopicEdgeTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.{Router, TopicEdge}

  test "family routing" do
    assert Router.family(%{"op" => "send"}) == :message
    assert Router.family("pause_all") == :autonomy
    assert Router.family("nope") == :unknown
    assert Router.topic_of(%{"topic" => "t"}) == "t"
    refute Router.enabled?(%{"topic" => "t-never"})
  end

  test "run keeps order and survives a crashing fun" do
    t = "te-#{System.unique_integer([:positive])}"
    assert {:ok, 1} = TopicEdge.run(t, fn -> 1 end)
    assert {:error, "boom"} = TopicEdge.run(t, fn -> raise "boom" end)
    assert {:ok, 2} = TopicEdge.run(t, fn -> 2 end)
  end

  test "a topic blocked in an io job does not delay another topic" do
    a = "ta-#{System.unique_integer([:positive])}"
    b = "tb-#{System.unique_integer([:positive])}"
    assert :ok = TopicEdge.io(a, :slow, fn -> Process.sleep(2_000) end)
    assert :busy = TopicEdge.io(a, :slow, fn -> :ok end)
    {us, r} = :timer.tc(fn -> TopicEdge.run(b, fn -> :sent end) end)
    assert r == {:ok, :sent}
    assert us < 200_000
    assert {:ok, :quick} = TopicEdge.run(a, fn -> :quick end)
  end

  test "killing one topic edge leaves another" do
    a = "ka-#{System.unique_integer([:positive])}"
    b = "kb-#{System.unique_integer([:positive])}"
    {:ok, _} = TopicEdge.run(a, fn -> 1 end)
    {:ok, _} = TopicEdge.run(b, fn -> 1 end)
    pb = TopicEdge.whereis(b)
    pa = TopicEdge.whereis(a)
    ref = Process.monitor(pa)
    Process.exit(pa, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    Process.sleep(50)
    assert TopicEdge.whereis(b) == pb
    assert {:ok, 3} = TopicEdge.run(a, fn -> 3 end)
  end

  test "harness impl defaults to jcode, fake wins" do
    assert Polianka.Harness.impl([]) == Polianka.Harness.Jcode
    assert Polianka.Harness.impl(harness: Foo) == Foo
    assert {:module, _} = Code.ensure_loaded(Polianka.Harness.Jcode)
  end
end
