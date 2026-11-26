defmodule PoliankaWeb.DeclaredDoneDotTest do
  # the green dot on a sidebar row: the session declared its whole task done and only Lili's complete is left
  use ExUnit.Case, async: true
  alias PoliankaWeb.Sidebar

  defp n(over),
    do:
      Map.merge(
        %{status: "idle", live: false, done: false, unread: nil, kids: [], rep_new: 0, declared_done: false},
        over
      )

  defp html(s), do: Phoenix.LiveViewTest.rendered_to_string(Sidebar.mark(%{n: s, __changed__: nil}))

  test "a declared-done session shows a green dot, shapes only" do
    h = html(n(%{declared_done: true}))
    assert h =~ ~s(rk dn)
    assert h =~ "Done, waiting for you to complete"
    assert h |> String.replace(~r/<[^>]*>/, "") |> String.trim() == ""
  end

  test "no flag, no dot" do
    refute html(n(%{})) =~ "rk"
    refute html(Map.delete(n(%{}), :declared_done)) =~ "rk"
  end

  test "an ask outranks the green dot; a changed report and the faint ended dot yield to a declared-done green dot" do
    assert html(n(%{declared_done: true, status: "needs_you"})) =~ "rk ask"
    refute html(n(%{declared_done: true, status: "needs_you"})) =~ "rk dn"
    h = html(n(%{declared_done: true, unread: :report, rep_new: 1}))
    assert h =~ "rk dn"
    refute h =~ "rk rep"
    refute h =~ "rk ud"
    h = html(n(%{declared_done: true, unread: :ended}))
    assert h =~ "rk dn"
    refute h =~ "rk ud"
  end

  test "when the green dot clears, the blue report and faint ended dots apply again" do
    assert html(n(%{declared_done: false, unread: :report, rep_new: 1})) =~ "rk rep"
    refute html(n(%{declared_done: false, unread: :report, rep_new: 1})) =~ "rk dn"
    assert html(n(%{declared_done: false, unread: :ended})) =~ "rk ud"
    refute html(n(%{declared_done: false, unread: :ended})) =~ "rk dn"
  end

  test "the state words are unchanged and the css paints it green" do
    assert {"idle", "idle"} = Sidebar.state_word(n(%{declared_done: true}))
    assert File.read!("priv/static/core.css") =~ ".rk.dn{background:var(--green-fg)}"
  end
end
