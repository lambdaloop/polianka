defmodule Polianka.EdgeLink.TopicCreateTest do
  use ExUnit.Case, async: false
  alias Polianka.EdgeLink.Core

  setup do
    Polianka.Config.put_test(:local_edge, true)
    Polianka.Config.put_test(:remote_edges, true)
    test = self()

    create = fn name, kw ->
      send(test, {:create, name, kw})
      {:ok, %{topic: "t_new", manager: "s_mgr"}}
    end

    %{create: create, edges: %{"ws1-host" => %{up: true, since: 0}, "down" => %{up: false, since: 0}}}
  end

  defp frame(args \\ %{}),
    do: %{
      "t" => "tool_req",
      "req_id" => "create-42",
      "tool" => "_topic_create",
      "args" => Map.merge(%{"name" => "proj", "cwd" => "/w/proj", "slug" => "proj", "host" => "evil"}, args)
    }

  defp push(edge, f, opts) do
    assert :ok = Core.tool_req(edge, f, self(), opts)
    assert_receive {:edge_push, res}, 5_000
    res
  end

  test "creates on the authenticated edge and answers the same req_id", %{create: create, edges: edges} do
    res = push("ws1-host", frame(), create: create, edges: edges)
    assert %{"t" => "tool_res", "req_id" => "create-42", "ok" => true} = res
    assert res["details"] == %{"topic" => "t_new", "manager" => "s_mgr"}
    assert_received {:create, "proj", kw}
    assert kw[:host] == "ws1-host"
    assert kw[:cwd] == "/w/proj" and kw[:slug] == "proj" and kw[:explicit] == true
  end

  test "refused when core does not accept remote edges", %{create: create, edges: edges} do
    Polianka.Config.put_test(:remote_edges, false)
    res = push("ws1-host", frame(), create: create, edges: edges)
    assert %{"req_id" => "create-42", "ok" => false, "text" => "_topic_create refused" <> _} = res
    refute_received {:create, _, _}
  end

  test "refused on a core-only node unless remote_edges is literally on", %{create: create, edges: edges} do
    Polianka.Config.put_test(:local_edge, false)
    Polianka.Config.put_test(:remote_edges, nil)
    res = push("ws1-host", frame(), create: create, edges: edges)
    assert %{"ok" => false, "text" => "_topic_create refused" <> _} = res
    refute_received {:create, _, _}
  end

  test "refused for an unknown or offline edge", %{create: create, edges: edges} do
    for e <- ["stranger", "down", nil] do
      res = push(e, frame(), create: create, edges: edges)
      assert %{"req_id" => "create-42", "ok" => false, "text" => "_topic_create refused" <> _} = res
    end

    refute_received {:create, _, _}
  end

  test "a failing create and a missing name answer an error", %{edges: edges} do
    res = push("ws1-host", frame(), create: fn _, _ -> {:error, :boom} end, edges: edges)
    assert %{"ok" => false, "text" => ":boom"} = res
    res = push("ws1-host", frame(%{"name" => ""}), create: fn _, _ -> flunk("no create") end, edges: edges)
    assert %{"ok" => false, "text" => "_topic_create: missing name"} = res
  end
end
