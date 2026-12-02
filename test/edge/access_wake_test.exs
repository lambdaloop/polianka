defmodule Polianka.Edge.Runtime.AccessWakeTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.AccessWake

  defp hooks do
    me = self()
    %{note: fn sid, t -> send(me, {:note, sid, t}) end, manager: fn sid, t -> send(me, {:manager, sid, t}) end}
  end

  defp intent(id, at, o \\ %{}),
    do: Map.merge(%{"ask" => %{"id" => id}, "session" => "s1", "topic" => "t1", "at" => at}, o)

  test "a failed grant wakes the session and the manager with what is missing and the remedy" do
    :ok = AccessWake.not_applied("s1", "a_1", "set_access refused", hooks())

    assert_received {:note, "s1", st}
    assert st =~ "was recorded but the grant was not applied"
    assert st =~ "set_access refused"
    assert st =~ "hub_access_request with repair: true"

    assert_received {:manager, "s1", mt}
    assert mt =~ "failed to apply"
    assert mt =~ "a_1"
    assert mt =~ "hub_access_request with repair: true"
  end

  test "the manager text matches the manager queue's wake pattern" do
    assert AccessWake.manager_text("s1", "a_1", "x") =~ ~r/fail|reject|not run|error|denied|timed out/i
  end

  test "an intent waiting past the bound wakes both once, a younger one does not" do
    o = Map.merge(hooks(), %{now: 1_000, bound: 60, pending: [intent("old", 900), intent("young", 970)]})

    assert AccessWake.sweep("t1", o) == ["old"]
    assert_received {:note, "s1", text}
    assert text =~ "nothing was applied within 60 s"
    assert_received {:manager, "s1", _}
    refute_received {:note, _, _}
  end

  test "an intent already announced is not announced again" do
    o = Map.merge(hooks(), %{now: 1_000, bound: 60, pending: [intent("old", 900, %{"woken_at" => 960})]})
    assert AccessWake.sweep("t1", o) == []
    refute_received {:note, _, _}
  end
end
