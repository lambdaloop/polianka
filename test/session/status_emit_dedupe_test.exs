defmodule Polianka.Session.StatusEmitDedupeTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server.Fanout

  # the source drops a status equal to the last one it published, so the store's dedupe is only a backstop
  test "an unchanged status is not published again" do
    ev = %{"ev" => "tool_start", "name" => "bash"}
    d = %{last_status: Fanout.status_for(%{}, ev)}
    assert {_, _} = d.last_status
    # publish needs a live session: reaching it with this bare map would crash
    assert Fanout.emit_status(d, ev) == d
  end
end
