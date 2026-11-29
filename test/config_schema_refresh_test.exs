defmodule Polianka.ConfigSchemaRefreshTest do
  use ExUnit.Case, async: false

  alias Polianka.Config.Schema

  test "a key missing from the cached index is found by rebuilding it, not reported unknown" do
    :persistent_term.put({Schema, :index}, %{})
    assert %{name: :effort_defaults} = Schema.get(:effort_defaults)
    assert Schema.get(:effort_defaults)
    assert Schema.get(:no_such_key_at_all) == nil
  end
end
