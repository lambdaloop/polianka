defmodule PoliankaWeb.PageWarmerArchivedTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.PageWarmer

  test "B211: an archived topic is skipped by the overview warm-up" do
    assert PageWarmer.archived?(%{archived: true, id: "t1"})
    assert PageWarmer.archived?(%{"archived" => 1})
    refute PageWarmer.archived?(%{archived: false, id: "t2"})
    refute PageWarmer.archived?(%{id: "t3"})
  end
end
