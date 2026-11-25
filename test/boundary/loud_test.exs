defmodule Polianka.Boundary.LoudTest do
  # the old bad shapes still fall back to a safe value, but now the fallback is logged and counted
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Polianka.Counters
  alias PoliankaWeb.ReportLive.Model
  alias Polianka.Core.ToolHandler.Report

  setup do
    Counters.reset()
    :ok
  end

  test "Boundary.rejected logs the input and counts the site" do
    log = capture_log(fn -> assert :ok = Polianka.Boundary.rejected(:unit_site, {:t, 1}, :bad) end)
    assert log =~ "unit_site"
    assert log =~ "unreadable input"
    assert Counters.count(:unit_site) == 1
  end

  test "Model.one on a tuple (the crash shape) is nil, logged and counted" do
    log = capture_log(fn -> assert Model.one({:t, 1}) == nil end)
    assert log =~ "ledger_text"
    assert Counters.count(:ledger_text) == 1
  end

  test "a readable value does not count" do
    assert Model.one(%{"text" => "keep pages"}) == "keep pages"
    assert Counters.count(:ledger_text) == 0
  end

  test "goal_item on an unreadable done_when item is an open item, logged and counted" do
    log = capture_log(fn -> assert %{"state" => "open"} = Report.goal_item(self()) end)
    assert log =~ "ledger_done_when"
    assert Counters.count(:ledger_done_when) == 1
  end
end
