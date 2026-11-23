defmodule PoliankaWeb.StatusControllerTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest

  test "GET /status renders the real Health.report (nested store/backup maps)" do
    h = Polianka.Health.report()
    assert is_map(h.store)
    conn = PoliankaWeb.StatusController.index(build_conn(:get, "/status"), %{})
    assert conn.status == 200
    assert conn.resp_body =~ "backup"
    assert conn.resp_body =~ "wedged: "
  end

  test "nested maps and lists render without raising" do
    s = PoliankaWeb.StatusController.inspect_v(%{a: %{b: [1, %{c: nil}]}, d: {:x, 1}, e: ["s", :t]})
    assert s =~ "a: {b: [1, {c: }]}"
    assert s =~ "d: {:x, 1}"
    assert s =~ "e: [s, t]"
  end
end
