defmodule Polianka.Tools.Hub.DoneFlagTest do
  # A session that files its final report (contact_parent reason "done") is flagged as finished,
  # so Loose ends can offer "finished, waiting for you to mark it complete".
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_done_flag"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    ToolHost.topic(@topic, @root, name: "doneflag", host: "ws1", folder: folder)
    :ok
  end

  defp declared?(events, sid),
    do:
      Enum.any?(events, fn e ->
        e["type"] == "session.status" and e["node"] == sid and get_in(e, ["payload", "declared_done"]) == true
      end)

  test "a final report flags the session as declared done, a progress report does not" do
    assert ToolHost.call(@topic, 1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = "s_" <> String.downcase(ToolHost.req(1))

    r = ToolHost.call(@topic, 2, "contact_parent", %{"reason" => "fyi", "message" => "halfway"}, kid)
    assert r["ok"], inspect(r)
    refute declared?(ToolHost.events(@topic), kid)

    r = ToolHost.call(@topic, 3, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid)
    assert r["ok"], inspect(r)
    assert declared?(ToolHost.events(@topic), kid)
  end
end
