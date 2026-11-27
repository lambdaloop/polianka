defmodule PoliankaWeb.DupBeaconTest do
  use ExUnit.Case, async: true
  import Phoenix.ConnTest
  import ExUnit.CaptureLog

  alias PoliankaWeb.{DupBeacon, DupBeaconController}

  test "the detector script groups user rows by text and ts and posts to the beacon route" do
    js = DupBeacon.js()
    assert js =~ ".entry.user"
    assert js =~ "dataset.ts"
    assert js =~ "/api/dup_beacon"
    assert js =~ "MutationObserver"
    assert js =~ "window.__dupBeacon"
    # a sent bubble (pend) beside a stored row with the same text is grouped too
    assert js =~ "classList.contains('pend')"
  end

  test "a beacon is logged with its row ids and patch kinds, and answers 204" do
    payload = %{
      "path" => "/n/s_1",
      "text" => "are you running python -C while true pass|2026-11-25T00:10:00Z",
      "rows" => [
        %{"id" => "e-a", "ts" => "2026-11-25T00:10:00Z", "stream" => "0", "status" => "read"},
        %{"id" => "e-b", "ts" => "2026-11-25T00:10:00Z", "stream" => "0", "status" => "read"}
      ],
      "patches" => [%{"kind" => "add", "ids" => ["e-b"]}]
    }

    conn = build_conn(:post, "/api/dup_beacon", payload)
    log = capture_log(fn -> assert conn |> DupBeaconController.create(payload) |> Map.fetch!(:status) == 204 end)

    assert log =~ "dup_beacon"
    assert log =~ "e-a"
    assert log =~ "e-b"
    assert log =~ "patches"
  end
end
