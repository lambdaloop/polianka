defmodule PoliankaWeb.ReportsReadErrorsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PoliankaWeb.Read.Reports

  test "a failed report table read shows no rows and logs why" do
    log =
      capture_log(fn ->
        assert Reports.rows_or_none({:error, :timeout}, "report table results of topic t1") == []
      end)

    assert log =~ "report table results of topic t1 unreadable"
    assert log =~ ":timeout"
  end

  test "a good report table read passes its rows through without a log line" do
    log =
      capture_log(fn ->
        assert Reports.rows_or_none({:ok, [%{"id" => "r_1"}]}, "x") == [%{"id" => "r_1"}]
      end)

    assert log == ""
  end

  test "a failed session.reported read shows no report and logs why" do
    log =
      capture_log(fn ->
        assert Reports.reported_rows({:error, :timeout}, "s_1") == []
      end)

    assert log =~ "reported s_1: session.reported read failed"
  end

  test "a readable session.reported payload keeps its fields and gets its time" do
    log =
      capture_log(fn ->
        assert [%{"result_ids" => ["r_1"], "at" => "2026-12-05T22:47:18Z"}] =
                 Reports.reported_rows({:ok, [["2026-12-05T22:47:18Z", ~s({"result_ids":["r_1"]})]]}, "s_1")
      end)

    assert log == ""
  end

  test "an undecodable session.reported payload is logged and kept as an empty report" do
    log =
      capture_log(fn ->
        assert [%{"at" => "2026-12-05T22:47:18Z"} = p] =
                 Reports.reported_rows({:ok, [["2026-12-05T22:47:18Z", <<0x28, 0xB5, 0x2F, 0xFD, 1, 2>>]]}, "s_1")

        refute Map.has_key?(p, "result_ids")
      end)

    assert log =~ "reported s_1: session.reported at 2026-12-05T22:47:18Z is not a JSON object"
  end
end
