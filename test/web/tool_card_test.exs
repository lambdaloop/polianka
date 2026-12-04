defmodule PoliankaWeb.ToolCardTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.Fixtures
  require Phoenix.LiveViewTest

  defp get(path) do
    Plug.Test.conn(:get, path)
    |> Plug.Test.init_test_session(%{"user" => "lili"})
    |> PoliankaWeb.Router.call(PoliankaWeb.Router.init([]))
  end

  defp call(ids, eid, name, args, out, ord) do
    [
      {"transcript_entry", "#{ids.root}/#{eid}", ids.root,
       %{
         "node" => ids.root,
         "entry_id" => eid,
         "ord" => ord,
         "kind" => "tool_call",
         "role" => "assistant",
         "body" => %{"text" => "", "tool" => %{"call_id" => "k#{eid}", "name" => name, "args" => args}}
       }},
      {"transcript_entry", "#{ids.root}/#{eid}r", ids.root,
       %{
         "node" => ids.root,
         "entry_id" => "#{eid}r",
         "ord" => ord + 1,
         "kind" => "tool_result",
         "role" => "tool",
         "body" => %{"text" => out, "tool" => %{"call_id" => "k#{eid}", "name" => name}}
       }}
    ]
  end

  setup do
    Fixtures.start_core()
    ids = Fixtures.seed_topic(transcript: 0)

    ents =
      call(
        ids,
        "sp",
        "hub_spawn",
        %{
          "name" => "worker",
          "task" => "Find the **bug**",
          "mode" => "build",
          "model" => "anthropic/claude-sonnet-5-5",
          "done_when" => ["tests pass"]
        },
        "spawned worker (#{ids.child})",
        1
      ) ++
        call(
          ids,
          "odd",
          "hub_spawn",
          %{"task" => %{"x" => 1}, "role" => ["a"], "model" => 7, "done_when" => [%{"k" => "v"}, 3], "name" => "w2"},
          "spawned w2",
          9
        ) ++
        call(
          ids,
          "oh",
          "hub_send",
          %{"to" => "worker", "message" => 5, "reason" => %{"r" => 1}, "as" => ["x"]},
          "ok",
          11
        ) ++
        call(ids, "hs", "hub_send", %{"to" => "worker", "message" => "please rebase"}, "Delivered to worker.", 3) ++
        call(ids, "ha", "hub_action", %{"name" => "deploy", "intent" => "x"}, "act_ab12cd running", 5) ++
        call(ids, "bx", "bash", %{"command" => "ls"}, "ok", 7)

    Polianka.EventStore.entity_put_many(Fixtures.store(), ents, 5_000)
    {:ok, ids}
  end

  test "a hub_spawn row opens the spawned session's card with a link to it", c do
    r = get("/frag/toolcard/#{c.root}/sp")
    assert r.status == 200
    b = r.resp_body

    assert b =~ ~s(href="/n/#{c.child}") and b =~ "<strong>bug</strong>" and b =~ "tests pass" and
             b =~ "claude-sonnet-5-5"
  end

  test "agent args of the wrong type render as text and do not crash the card", c do
    for eid <- ["odd", "oh"] do
      r = get("/frag/toolcard/#{c.root}/#{eid}")
      assert r.status == 200
    end
  end

  test "hub_send opens the target session, hub_action the run; other tools have no card", c do
    s = get("/frag/toolcard/#{c.root}/hs")
    assert s.status == 200 and s.resp_body =~ ~s(href="/n/#{c.child}") and s.resp_body =~ "please rebase"
    a = get("/frag/toolcard/#{c.root}/ha")
    assert a.status == 200 and a.resp_body =~ "act_ab12cd" and a.resp_body =~ "deploy"
    assert get("/frag/toolcard/#{c.root}/bx").status == 422
    assert get("/frag/toolcard/#{c.root}/nope").status == 404
  end

  test "the tool row carries the popup url only for hub tools", c do
    e = %{
      "entry_id" => "sp",
      "kind" => "tool_call",
      "body" => %{"tool" => %{"name" => "hub_spawn", "call_id" => "k", "args" => %{"name" => "worker"}}}
    }

    html =
      Phoenix.LiveViewTest.render_component(&PoliankaWeb.SessionLive.Components.entry/1, e: e, id: "e-sp", nid: c.root)

    assert html =~ ~s(data-pop="/frag/toolcard/#{c.root}/sp")
    e2 = put_in(e, ["body", "tool", "name"], "bash")

    refute Phoenix.LiveViewTest.render_component(&PoliankaWeb.SessionLive.Components.entry/1,
             e: e2,
             id: "e-b",
             nid: c.root
           ) =~ "data-pop"
  end

  test "a start ask whose proposal is only an id string does not crash the card" do
    ask = fn p -> %{"irreversible_class" => "access", "access" => %{"op" => "start", "proposal" => p}} end
    refute PoliankaWeb.ToolCardController.start_ask?(ask.("p_01m831b7wp46r9gd6y6d7sv0s6"), "s1")
    assert PoliankaWeb.ToolCardController.start_ask?(ask.(%{"session" => "s1"}), "s1")
  end
end
