defmodule Polianka.SettingsProjectionTest do
  # session.settings_changed updates the session's settings; a spawn payload can carry them
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, payload) do
    %{
      "id" => "e_" <> Integer.to_string(System.unique_integer([:positive])),
      "topic" => "t_1",
      "seq" => nil,
      "node" => "s_1",
      "gen" => 1,
      "ts" => "2026-11-10T00:00:00.000Z",
      "received_at" => "2026-11-10T00:00:00.000Z",
      "type" => type,
      "class" => nil,
      "takeaway" => nil,
      "origin" => "ext",
      "v" => 1,
      "payload" => payload
    }
  end

  defp row(st), do: st |> Projection.rows("sessions") |> Enum.find(&(&1["id"] == "s_1"))

  defp base do
    Projection.new()
    |> Projection.apply(ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => "t"}, "gen" => 1}))
  end

  test "spawn payload settings are stored and a change replaces them" do
    first = %{"access" => ["read"], "pace" => "solo", "plan" => "off"}

    st =
      Projection.apply(
        base(),
        ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w", "settings" => first}})
      )

    assert row(st)["settings"] == first

    next = %{"access" => ["read", "code"], "pace" => "solo", "plan" => "first"}

    st =
      Projection.apply(
        st,
        ev("session.settings_changed", %{
          "node" => "s_1",
          "setting" => "plan",
          "from" => "off",
          "to" => "first",
          "settings" => next
        })
      )

    assert row(st)["settings"] == next
  end

  test "a session without settings keeps none (derived from its type on read)" do
    st =
      Projection.apply(base(), ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))

    assert row(st)["settings"] in [nil, %{}]
  end
end
