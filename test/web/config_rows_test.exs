defmodule PoliankaWeb.ConfigRowsTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.ConfigRows

  test "global rows list user-settable keys with value and source, never the test seams" do
    rows = ConfigRows.rows()
    keys = Enum.map(rows, & &1.key)
    assert "ack_clear_ms" in keys
    refute "session_stall_ms" in keys
    r = Enum.find(rows, &(&1.key == "ack_clear_ms"))
    assert r.type == :ms and r.editable and r.source in [:default, :user, :project, :app_env, :test]
  end

  test "topic rows only list keys that allow a topic override" do
    keys = ConfigRows.rows("t1") |> Enum.map(& &1.key)
    assert "tool_deadline_ms" in keys
    refute "ack_clear_ms" in keys
  end

  test "parse by type" do
    assert ConfigRows.parse("ack_clear_ms", " 12 ") == {:ok, 12}
    assert {:error, _} = ConfigRows.parse("ack_clear_ms", "1.5")
    assert {:error, _} = ConfigRows.parse("no_such_key_x", "1")
    assert {:error, _} = ConfigRows.parse("model_prices", "x")
  end

  test "grouped keeps the schema's group order" do
    groups = ConfigRows.rows() |> ConfigRows.grouped() |> Enum.map(&elem(&1, 0))
    assert groups == Enum.filter(Polianka.Config.Schema.groups(), &(&1 in groups))
  end
end
