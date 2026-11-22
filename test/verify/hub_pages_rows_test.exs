defmodule Polianka.Verify.HubPagesRowsTest do
  @moduledoc "Parity verify: hub page rows (hub-parity-review/parity.md). Open rows are tagged :pending_fix."
  use ExUnit.Case, async: true

  defp routed?(path), do: Phoenix.Router.route_info(PoliankaWeb.Router, "GET", path, "localhost") != :error

  test "route probe sees existing pages and rejects absent ones" do
    assert routed?("/t/t1/grants")
    refute routed?("/no/such/page/at/all")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 17 route missing"
  test "hub 17: GET /t/t1/build has a page" do
    assert routed?("/t/t1/build")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 19 route missing"
  test "hub 19: GET /t/t1/policies has a page" do
    assert routed?("/t/t1/policies")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 20 route missing"
  test "hub 20: GET /t/t1/audit has a page" do
    assert routed?("/t/t1/audit")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 21 route missing"
  test "hub 21: GET /compare has a page" do
    assert routed?("/compare")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 22 route missing"
  test "hub 22: GET /t/t1/metrics has a page" do
    assert routed?("/t/t1/metrics")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 23 route missing"
  test "hub 23: GET /t/t1/docs has a page" do
    assert routed?("/t/t1/docs")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 24 route missing"
  test "hub 24: GET /t/t1/evals has a page" do
    assert routed?("/t/t1/evals")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 25 route missing"
  test "hub 25: GET /t/t1/sandbox has a page" do
    assert routed?("/t/t1/sandbox")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 28 route missing"
  test "hub 28: GET /n/n1/subagents has a page" do
    assert routed?("/n/n1/subagents")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 29 route missing"
  test "hub 29: GET /n/n1/tool/c1 has a page" do
    assert routed?("/n/n1/tool/c1")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 30 route missing"
  test "hub 30: GET /diff has a page" do
    assert routed?("/diff")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 31 route missing"
  test "hub 31: GET /md/abc has a page" do
    assert routed?("/md/abc")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 34 route missing"
  test "hub 34: GET /admin has a page" do
    assert routed?("/admin")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 37 route missing"
  test "hub 37: GET /t/t1/modes has a page" do
    assert routed?("/t/t1/modes")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 56 route missing"
  test "hub 56: GET /frag/digest/t1 has a page" do
    assert routed?("/frag/digest/t1")
  end
end
