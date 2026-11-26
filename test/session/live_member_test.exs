defmodule Polianka.Session.LiveMemberTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server

  # a swarm member counts as a live helper (it holds the daemon) unless it finished and reported back
  describe "live_member?/1" do
    test "running and idle helpers are live" do
      assert Server.live_member?(%{"status" => "running"})
      assert Server.live_member?(%{"status" => "spawned"})

      assert Server.live_member?(%{
               "status" => "ready",
               "role" => "coordinator",
               "report_back_to_session_id" => "p",
               "latest_completion_report" => "done"
             })
    end

    test "a ready helper without a completion report or a session to report to stays live" do
      assert Server.live_member?(%{"status" => "ready", "role" => "agent"})
      assert Server.live_member?(%{"status" => "ready", "report_back_to_session_id" => "p"})

      assert Server.live_member?(%{
               "status" => "ready",
               "report_back_to_session_id" => "",
               "latest_completion_report" => "done"
             })

      assert Server.live_member?(%{
               "status" => "ready",
               "report_back_to_session_id" => "p",
               "latest_completion_report" => ""
             })
    end

    test "a ready helper that reported back, and terminal ones, are not live" do
      refute Server.live_member?(%{
               "status" => "ready",
               "role" => "agent",
               "report_back_to_session_id" => "p",
               "latest_completion_report" => "all done"
             })

      refute Server.live_member?(%{"status" => "completed"})
      refute Server.live_member?(%{"status" => "failed"})
      refute Server.live_member?(%{"status" => "stopped"})
    end
  end

  test "live_swarm?/1 ignores the session itself and finished helpers" do
    home = Path.join(System.tmp_dir!(), "pe-live-member-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(home) end)
    File.mkdir_p!(Path.join(home, "state/swarm"))

    write = fn members ->
      File.write!(
        Path.join(home, "state/swarm/s.json"),
        JSON.encode!(%{"updated_at_unix_ms" => 1, "members" => members})
      )
    end

    done = %{
      "session_id" => "h1",
      "status" => "ready",
      "role" => "agent",
      "report_back_to_session_id" => "p",
      "latest_completion_report" => "ok"
    }

    write.([done, %{"session_id" => "me", "status" => "running"}])
    refute Server.live_swarm?(%{home: home, jsid: "me"})
    write.([done, %{"session_id" => "h2", "status" => "running"}])
    assert Server.live_swarm?(%{home: home, jsid: "me"})
  end
end
