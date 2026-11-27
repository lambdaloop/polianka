defmodule Polianka.Session.Server.SeenCmdsTest do
  @moduledoc """
  The hub command ids a session has taken (`seen_cmds`): memory and the state file keep the same number, so a
  restart does not forget an id the running session still refused as a duplicate.
  """
  use ExUnit.Case, async: false
  alias Polianka.Session.Server.{Data, Persist}

  setup do
    home = Path.join(System.tmp_dir!(), "pe-seen-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf(home) end)
    {:ok, home: home}
  end

  test "a restart keeps every id the memory kept", %{home: home} do
    # the cap `Sends` keeps in memory
    max = 2_000
    ids = for i <- 1..(max + 500), do: "cmd-#{i}"
    # what Sends keeps in memory
    kept = Enum.take(ids, -max)
    d = %Data{id: "seen1", jsid: "session_seen1", home: home, seen_cmds: kept}

    assert :ok = Persist.write_state(d)
    back = Persist.recover(%Data{id: "seen1", home: home})
    assert length(back.seen_cmds) == max
    assert back.seen_cmds == kept
  end
end
