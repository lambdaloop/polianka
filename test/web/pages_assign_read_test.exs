defmodule PoliankaWeb.PagesAssignReadTest do
  use ExUnit.Case, async: false

  alias PoliankaWeb.HomeLive.Pages

  defmodule FlakyRead do
    def thing("bad"), do: {:error, "store down"}
    def thing(id), do: {:ok, "value " <> id}
    def other(_), do: {:ok, "other"}
    def broken(_), do: {:error, "other store down"}
  end

  setup do
    Polianka.Config.put_test(:test_web_read, FlakyRead)
    {:ok, socket: %Phoenix.LiveView.Socket{}}
  end

  test "a later good read clears the banner of the same key", %{socket: s} do
    s = Pages.assign_read(s, :thing, :thing, ["bad"], nil)
    assert s.assigns.load_error == "store down"
    assert s.assigns.thing == nil

    s = Pages.assign_read(s, :thing, :thing, ["ok"], nil)
    assert s.assigns.load_error == nil
    assert s.assigns.thing == "value ok"
  end

  test "another key's error stays while one key recovers", %{socket: s} do
    s = s |> Pages.assign_read(:thing, :thing, ["bad"], nil) |> Pages.assign_read(:b, :broken, [1], nil)
    s = Pages.assign_read(s, :thing, :thing, ["ok"], nil)
    assert s.assigns.load_error == "other store down"
  end
end
