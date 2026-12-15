defmodule PoliankaWeb.ClaimPickTest do
  # Studio versions are claims now: Lili picks one version of a claim in its popup's Revisions
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  alias Polianka.Topic
  alias PoliankaWeb.Actions.Sessions
  alias PoliankaWeb.{Fixtures, Read}
  alias PoliankaWeb.ReportLive.Components, as: C
  alias PoliankaWeb.ReportLive.Model.Feed

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    c = Fixtures.seed_topic()
    {:ok, _} = Read.table(c.topic, "sessions", [])
    {:ok, c}
  end

  defp claim(c, id, text, sup \\ nil) do
    res = %{"id" => id, "claim" => text, "status" => "accepted", "node" => c.child, "supersedes" => sup}
    res = if sup, do: Map.merge(res, %{"version_kind" => "revised", "reason" => "warmer"}), else: res
    {:ok, _} = Topic.append(c.topic, [Fixtures.ev(c.child, "result.created", %{"result" => res})])
  end

  defp find_head(c, id) do
    {:ok, rows} = Read.table(c.topic, "results", [])
    Enum.find(Feed.heads(rows), &(&1["id"] == id))
  end

  defp head(c, id) do
    Polianka.TestWait.until(fn -> find_head(c, id) end)
    find_head(c, id)
  end

  test "a pick records on the newest version, reads back in the popup and messages the session once", c do
    claim(c, "r_v1", "plot v1")
    claim(c, "r_v2", "plot v2", "r_v1")
    assert %{"older" => [_]} = head(c, "r_v2")

    assert {:error, {:bad_arg, _}} = Sessions.pick_version("r_v2", 3, topic: c.topic)
    assert {:error, :not_found} = Sessions.pick_version("r_nope", 1, topic: c.topic)
    assert {:error, {:bad_arg, _}} = Sessions.pick_version("r_v2", "1", topic: c.topic)

    # any version's id names the claim; the pick goes on its newest version
    assert {:ok, id} = Sessions.pick_version("r_v1", 1, topic: c.topic)
    {:ok, cmd} = Topic.get_command(c.topic, id)
    assert cmd["args"]["rpc"]["message"] =~ ~s(Lili picked v1 of your claim "plot v2")
    assert cmd["idem_key"] == "pick:r_v2:1"

    Polianka.TestWait.until(fn -> find_head(c, "r_v2")["picked"] end)
    h = find_head(c, "r_v2")
    assert %{"v" => 1, "by" => "lili"} = h["picked"]
    assert Feed.claim_of(h).picked == 1
    # the same pick again changes nothing
    assert {:ok, :already} = Sessions.pick_version("r_v2", 1, topic: c.topic)
  end

  test "the popup shows a pill per version and Pick on the shown version; the picked one reads you picked; one version has none" do
    two = %{"id" => "r2", "claim" => "b", "older" => [%{"id" => "r1", "claim" => "a"}], "picked" => %{"v" => 1}}
    html = render_component(&C.claim_pop/1, c: Feed.claim_of(two), part: "top", rid: "r2")
    assert html =~ ~s(phx-value-id="r1")
    assert html =~ "latest"
    assert html =~ ~s(id="pick-r2-2")
    assert html =~ ~s(phx-click="pick_version")

    # the chat card's own (older, picked) version: you picked this, Latest ›
    old = Map.put(Feed.claim_of(two), :posted, 1)
    html = render_component(&C.claim_pop/1, c: old, part: "top", rid: "r2", here: "r1")
    refute html =~ ~s(id="pick-r2-1")
    assert html =~ "you picked this"
    assert html =~ "Latest ›"
    assert html =~ "here"

    one = render_component(&C.claim_pop/1, c: Feed.claim_of(%{"id" => "r3", "claim" => "c"}), part: "top", rid: "r3")
    refute one =~ "Pick"
    # without the result id (an old caller) there is no button
    refute render_component(&C.claim_pop/1, c: Feed.claim_of(two), part: "top") =~ "pick_version"
  end

  test "an event for a claim that is not there is ignored" do
    st = Polianka.Projection.new()
    ev = %{"type" => "claim.picked", "topic" => "t", "ts" => "x", "payload" => %{"result" => "r_x", "v" => 1}}
    assert Polianka.Projection.rows(Polianka.Projection.apply(st, ev), "results") == []
  end
end
