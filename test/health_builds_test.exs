defmodule Polianka.HealthBuildsTest do
  use ExUnit.Case, async: false

  alias Polianka.Health
  alias Polianka.Jcode.Builds

  setup do
    on_exit(fn -> Builds.put(nil) end)
    :ok
  end

  test "the health report carries a builds row, and a stale snapshot adds an old-build warning" do
    Builds.put(nil)
    assert %{builds: %{probed: false, stale: 0}} = Health.report()
    refute Enum.any?(Health.report().warnings, &(&1.warning =~ "old jcode build"))

    stale_row = %{
      "session" => "abcdef1234567",
      "role" => "manager",
      "run" => "/r/a",
      "launched" => "old",
      "current" => "new",
      "state" => "stale",
      "action" => "would_restart"
    }

    :ok = Builds.put(%{current: "new", rows: [stale_row]})

    report = Health.report()
    assert %{builds: %{probed: true, stale: 1, stale_sessions: ["abcdef12"]}} = report
    assert Enum.any?(report.warnings, &(&1.warning =~ "old jcode build"))
  end
end
