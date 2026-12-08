defmodule Polianka.Verify.HubPagesRowsTest do
  @moduledoc "Parity verify: hub page rows (hub-parity-review/parity.md). Open rows are tagged :pending_fix."
  use ExUnit.Case, async: true

  defp routed?(path), do: Phoenix.Router.route_info(PoliankaWeb.Router, "GET", path, "localhost") != :error

  test "route probe sees existing pages and rejects absent ones" do
    assert routed?("/t/t1/grants")
    refute routed?("/no/such/page/at/all")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 20 route missing"
  test "hub 20: GET /t/t1/audit has a page" do
    assert routed?("/t/t1/audit")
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
  @tag skip: "pending_fix: hub row 29 route missing"
  test "hub 29: GET /n/n1/tool/c1 has a page" do
    assert routed?("/n/n1/tool/c1")
  end

  @tag :pending_fix
  @tag skip: "pending_fix: hub row 31 route missing"
  test "hub 31: GET /md/abc has a page" do
    assert routed?("/md/abc")
  end
end
