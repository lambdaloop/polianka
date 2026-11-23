defmodule Polianka.Session.AdoptResumeTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server

  defp h(msgs), do: Enum.map(msgs, fn {r, c} -> %{"role" => r, "content" => c} end)

  test "a history whose last turn got no reply is unanswered" do
    assert Server.unanswered?(h([{"user", "do it"}, {"assistant", "done"}, {"user", "next"}]))
    assert Server.unanswered?(h([{"user", "do it"}, {"system", "note"}]))
    refute Server.unanswered?(h([{"user", "do it"}, {"assistant", "done"}, {"system", "note"}]))
    refute Server.unanswered?([])
  end

  test "only adopted sessions not yet checked ask for their history" do
    base = %Server.Data{id: "s1", jsid: "j1", link: nil, conn: nil}
    # not adopted: nothing to check
    assert Server.adopt_check(base, %{}).adopt_checked == false
    refute Map.has_key?(Server.adopt_check(base, %{}), :adopt_req)
    # already checked in a previous run: stays checked, no request
    d = Server.adopt_check(%{base | adopted: true}, %{"adopt_checked" => true})
    assert d.adopt_checked == true and not Map.has_key?(d, :adopt_req)
  end
end
