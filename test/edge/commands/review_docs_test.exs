defmodule Polianka.Edge.Commands.ReviewDocsTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Commands.{Docs, Review}

  test "review delivery and reply" do
    assert {"o", "t"} = Review.delivery(%{"args" => %{"owner" => "o", "deliver" => "t"}})
    assert nil == Review.delivery(%{"args" => %{"owner" => "o"}})

    assert %{"result" => "r", "fact" => "f", "delivered" => true} =
             Review.result_reply(%{"args" => %{"result" => "r", "fact" => "f"}}, true)
  end

  test "find_result by args or command key" do
    rows = [%{"id" => "a"}, :junk, %{"id" => "b"}]
    assert %{"id" => "b"} = Review.find_result(rows, %{"args" => %{"result" => "b"}})
    assert %{"id" => "a"} = Review.find_result(rows, %{"result" => "a"})
    assert nil == Review.find_result(rows, %{})
  end

  test "context, ids, requests and spawn" do
    ctx =
      Review.context(%{"model" => "m", "focus" => "f"}, %{"node" => "n"}, %{"role" => "worker", "model" => "pm"}, [1], [
        2
      ])

    assert %{producer_model: "pm", producer_name: "n", producer_mode: "worker"} = ctx
    assert %{model: "m", focus: "f", cands: [1], series: [2]} = ctx
    assert Review.request_id(%{"cmd_id" => "c"}, "rv") == "c"
    assert Review.request_id(%{}, "rv") == "rv"
    res = %{"review_requests" => [%{"x" => 1}]}

    assert [%{"x" => 1}, %{"id" => "i", "reviewer" => "rv", "at" => "T", "y" => 2}] =
             Review.requests(res, %{"y" => 2}, "i", "rv", "T")

    assert %{"role" => "reviewer", "parent" => "r1", "model" => "m", "name" => "nm"} =
             Review.spawn_cmd("rv", "t", %{"name" => "nm"}, %{"id" => "r1"}, "m")

    assert %{"parent" => nil} = Review.spawn_cmd("rv", "t", %{}, nil, "m")
  end

  test "docs addressing" do
    s = %{
      "m" => %{"topic" => "t", "role" => "manager", "cwd" => "/r"},
      "w" => %{"topic" => "t", "role" => "worker", "cwd" => "/w"}
    }

    assert Docs.session_id(%{"args" => %{"node" => "n"}}, "x") == "n"
    assert Docs.session_id(%{}, "x") == "x"
    assert Docs.topic(%{}, %{"topic" => "t"}) == "t"
    assert Docs.topic(%{}, nil) == nil
    assert Docs.root_cwd(s, "t") == "/r"
    assert Docs.repo([repo: "/e"], "/r", nil) == "/e"
    assert Docs.repo([], nil, %{"cwd" => "/w"}) == "/w"
  end

  test "history reply shapes" do
    assert {:ok, [1]} = Docs.history_reply({:ok, %{"messages" => [1]}})
    assert {:ok, [2]} = Docs.history_reply({:ok, [2]})
    assert {:ok, [3]} = Docs.history_reply({:ok, %{"history" => 3}})
    assert {:error, :x} = Docs.history_reply({:error, :x})
  end
end
