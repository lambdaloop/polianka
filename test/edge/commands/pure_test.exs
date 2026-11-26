defmodule Polianka.Edge.CommandsPureTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Commands.{Autonomy, Message, Model}

  test "message normalize finds the rpc and stamps a human abort" do
    assert {%{"type" => "prompt", "message" => "hi"}, "c1"} =
             Message.normalize(%{"id" => "c1", "rpc" => %{"type" => "prompt", "message" => "hi"}}, 5)

    {r, "c2"} = Message.normalize(%{"cmd_id" => "c2", "via" => "web", "args" => %{"type" => "abort"}}, 7)
    assert r["stopped_by"] == %{"by" => "lili", "via" => "web", "at" => 7, "cmd" => "c2"}
    {r, _} = Message.normalize(%{"actor" => "agent", "rpc" => %{"type" => "abort"}}, 7)
    refute Map.has_key?(r, "stopped_by")
    {r, _} = Message.normalize(%{"rpc" => %{"type" => "abort", "send_now" => true}}, 7)
    refute Map.has_key?(r, "stopped_by")
  end

  test "model request" do
    assert Model.request("set_model", %{"args" => %{"a" => 1}, "model" => "m"}) == %{
             "a" => 1,
             "model" => "m",
             "type" => "set_model"
           }
  end

  test "autonomy plan" do
    assert {:error, _} = Autonomy.plan(%{"args" => %{"level" => "bad"}}, "s")
    assert {:session, "s", "hold"} = Autonomy.plan(%{"args" => %{"level" => "hold"}}, "s")
    assert {:topic, "t", nil} = Autonomy.plan(%{"topic" => "t", "args" => %{"node" => nil, "level" => nil}}, "s")
    assert {:error, "set_autonomy: topic required" <> _} = Autonomy.plan(%{"args" => %{"node" => nil}}, nil)
  end

  test "autonomy session events add control.applied only for hold" do
    assert [{"session.status", _}, {"autonomy.changed", %{"to" => "ask"}}] =
             Autonomy.session_events(%{}, "s", nil, "ask", "ask")

    assert [_, _, {"control.applied", %{"op" => "hold", "affected" => ["s"]}}] =
             Autonomy.session_events(%{"id" => "c"}, "s", nil, "hold", "hold")
  end

  test "autonomy per-topic slices round-trip over the legacy blob" do
    auto = %{"topics" => %{"a" => "hold"}, "pause_all" => %{"b" => %{"set" => ["s"], "prev" => nil}}}
    assert Autonomy.topics(auto) == ["a", "b"]
    assert Autonomy.slice(auto, "a") == %{"level" => "hold"}
    assert Autonomy.slice(auto, "zz") == %{}
    slices = Map.new(Autonomy.topics(auto), &{&1, Autonomy.slice(auto, &1)})
    assert Autonomy.merge(%{}, slices) == auto
    # a slice wins over a stale blob
    assert %{"topics" => %{"a" => "ask"}} =
             Autonomy.merge(%{"topics" => %{"a" => "hold"}}, %{"a" => %{"level" => "ask"}})

    assert Autonomy.key("a") == "autonomy:a"
  end
end
