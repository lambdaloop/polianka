defmodule Polianka.Tools.Hub.AccessManagerRouteTest do
  # approval-class access cards the topic's manager decides (topic grant, project roots, Pace / Plan, start):
  # each goes to the manager, which may allow inside the bounds and only decline outside them
  use ExUnit.Case, async: false
  @moduletag :capture_log
  alias Polianka.Projection
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_amr"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    ToolHost.topic(@topic, @root, name: "amr", host: "ws1", folder: folder)
    %{h: @topic, folder: folder}
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")
  defp sid(n), do: "s_" <> String.downcase(req(n))
  defp call(h, n, tool, args, from), do: ToolHost.call(h, n, tool, args, from)
  defp proj(h), do: ToolHost.projection(h)
  defp row(h, id), do: Db.get(proj(h), "asks", id)
  defp ids(a), do: Enum.map(a["options"], & &1["id"])

  defp spawn_kid(h, n, args) do
    assert call(h, n, "hub_spawn", Map.merge(%{"task" => "x"}, args), @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    sid(n)
  end

  defp ask_id(r), do: r["details"]["ask"] || Regex.run(~r/a_[0-9a-z]+/i, r["text"]) |> hd()

  test "Pace is the manager's to allow; Plan off is outside its bounds and may only be declined", %{h: h} do
    kid = spawn_kid(h, 1, %{"name" => "kid", "preset" => "build"})
    pace = call(h, 2, "hub_access_request", %{"add" => %{"pace" => "together"}, "why" => "focus"}, kid)
    assert pace["ok"], inspect(pace)
    p = row(h, ask_id(pace))
    assert get_in(p, ["access", "route"]) == "manager"
    refute get_in(p, ["access", "refusal"])
    assert call(h, 3, "hub_approve", %{"ask" => p["id"], "option" => "allow"}, @root)["ok"]

    plan = call(h, 4, "hub_access_request", %{"add" => %{"plan" => "off"}, "why" => "small change"}, kid)
    assert plan["ok"], inspect(plan)
    q = row(h, ask_id(plan))
    assert get_in(q, ["access", "route"]) == "manager"
    assert get_in(q, ["access", "refusal"]) =~ "Plan off"
    assert ids(q) == ["deny"]
    refused = call(h, 5, "hub_approve", %{"ask" => q["id"], "option" => "allow"}, @root)
    refute refused["ok"]
    assert inspect(refused) =~ "outside your bounds"
    assert call(h, 6, "hub_approve", %{"ask" => q["id"], "option" => "deny"}, @root)["ok"]
  end

  test "a project roots card goes to the manager, which may approve in-bounds roots; a too-wide root is refused with no card",
       %{
         h: h,
         folder: folder
       } do
    r = call(h, 1, "hub_propose_roots", %{"paths" => [Path.join(folder, "sub/repo")], "why" => "sibling repos"}, @root)
    assert r["ok"], inspect(r)
    a = row(h, ask_id(r))
    assert get_in(a, ["access", "route"]) == "manager"
    refute get_in(a, ["access", "refusal"])
    assert call(h, 2, "hub_approve", %{"ask" => a["id"], "option" => "approve"}, @root)["ok"]

    # "/" is refused by the roots validator before any card exists, so neither the manager nor Lili sees it
    b = call(h, 3, "hub_propose_roots", %{"paths" => ["/"], "why" => "everything"}, @root)
    refute b["ok"]
    assert b["text"] =~ "too wide"
  end

  test "a topic-wide grant goes to the manager; a broad write is outside its bounds and may only be declined", %{
    h: h,
    folder: folder
  } do
    w = Path.join(folder, "other/**")

    r =
      call(
        h,
        1,
        "hub_request_topic_access",
        %{"add" => %{"jobs" => true, "write" => [w]}, "why" => "cluster runs"},
        @root
      )

    assert r["ok"], inspect(r)
    a = row(h, ask_id(r))
    assert get_in(a, ["access", "route"]) == "manager"
    refute get_in(a, ["access", "refusal"])
    assert call(h, 2, "hub_approve", %{"ask" => a["id"], "option" => "allow"}, @root)["ok"]

    b = call(h, 3, "hub_request_topic_access", %{"add" => %{"write" => ["/**"]}, "why" => "everything"}, @root)
    assert b["ok"], inspect(b)
    bad = row(h, ask_id(b))
    assert get_in(bad, ["access", "route"]) == "manager"
    assert get_in(bad, ["access", "refusal"]) =~ "broad write"
    assert ids(bad) == ["deny"]
    refute call(h, 4, "hub_approve", %{"ask" => bad["id"], "option" => "allow"}, @root)["ok"]
  end

  test "a start card goes to the manager; outside the topic's bounds it may only cancel", %{h: h} do
    r =
      call(
        h,
        1,
        "hub_spawn",
        %{"task" => "edit", "name" => "in", "access" => %{"write" => ["/elsewhere/src/**"]}},
        @root
      )

    assert r["ok"], inspect(r)
    assert r["details"]["access_pending"] == true
    a = start_card(h, "in")
    assert get_in(a, ["access", "route"]) == "manager"
    refute get_in(a, ["access", "refusal"])
    assert ids(a) == ["start", "edit", "cancel"]
    assert call(h, 2, "hub_approve", %{"ask" => a["id"], "option" => "start"}, @root)["ok"]

    r2 = call(h, 3, "hub_spawn", %{"task" => "edit", "name" => "out", "access" => %{"write" => ["/**"]}}, @root)
    assert r2["ok"], inspect(r2)
    b = start_card(h, "out")
    assert get_in(b, ["access", "route"]) == "manager"
    assert get_in(b, ["access", "refusal"]) =~ "broad write"
    assert ids(b) == ["cancel"]
    refute call(h, 4, "hub_approve", %{"ask" => b["id"], "option" => "start"}, @root)["ok"]
    assert call(h, 5, "hub_approve", %{"ask" => b["id"], "option" => "cancel"}, @root)["ok"]
  end

  # the start card of a proposal named `name` (the topic folds its own events; wait for the projection)
  defp start_card(h, name) do
    Enum.find_value(1..200, fn _ ->
      p = proj(h)
      prop = Enum.find(Projection.rows(p, "proposals"), &(&1["name"] == name))
      card = prop && Db.get(p, "asks", prop["ask"])
      if card, do: card, else: Process.sleep(5) && nil
    end) || flunk("no start card for #{name}")
  end
end
