defmodule PoliankaWeb.HomeNodeClassTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.HomeLive

  defp classes(n, x), do: n |> HomeLive.node_class(x, false, false) |> Enum.filter(& &1) |> Enum.join(" ")

  test "a hot node with children is open in the first render" do
    assert classes(%{kind: "topic", hot: true}, true) =~ "open"
  end

  test "a hot node without children and a quiet node are not open" do
    refute classes(%{kind: "topic", hot: true}, false) =~ "open"
    refute classes(%{kind: "topic", hot: false}, true) =~ "open"
  end
end
