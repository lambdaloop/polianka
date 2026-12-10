defmodule PoliankaWeb.DeclaredDoneDotTest do
  # sessions no longer declare themselves done: no green dot on a sidebar row, whatever an old row carries.
  # The amber ask, blue report and faint ended marks stay.
  use ExUnit.Case, async: true
  alias PoliankaWeb.Sidebar

  defp n(over),
    do: Map.merge(%{status: "idle", live: false, done: false, unread: nil, kids: [], rep_new: 0}, over)

  defp html(s), do: Phoenix.LiveViewTest.rendered_to_string(Sidebar.mark(%{n: s, __changed__: nil}))

  test "no green dot, even for a row that still carries an old declared-done flag" do
    refute html(n(%{})) =~ "rk"
    refute html(n(%{declared_done: true})) =~ "rk"
    refute File.read!("priv/static/core.css") =~ ".rk.dn"
  end

  test "the ask, report and ended marks stay" do
    assert html(n(%{status: "needs_you"})) =~ "rk ask"
    assert html(n(%{unread: :report, rep_new: 1})) =~ "rk rep"
    assert html(n(%{unread: :ended})) =~ "rk ud"
  end
end
